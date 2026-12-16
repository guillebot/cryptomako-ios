import CryptoMakoS3
@testable import CryptoMakoVault
import Foundation
import XCTest

/// File Provider change tracking against FakeS3: "device B" (another S3 client, like
/// the Windows app) changes the bucket and "device A" (the iOS File Provider) must
/// report it through enumerateChanges, expire anchors it can't answer, and stay quiet
/// when nothing changed.
final class FakeS3ChangeTrackingTests: XCTestCase {
    private var scratch: URL!
    private let fake = FakeS3.shared
    private let passphrase = "longenough-passphrase"

    override func setUpWithError() throws {
        fake.reset()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-ct-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        fake.reset()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeStore() -> S3ObjectStore {
        S3ObjectStore(
            settings: S3Settings(endpoint: URL(string: "http://fake-s3.invalid")!, region: "us-east-1", bucket: "fake-bucket",
                                 accessKey: "AKIAFAKE", secretKey: "fake-secret", pathStyle: true),
            session: FakeS3.session(),
            putRetry: PutRetryPolicy(maxAttempts: 3, baseDelay: 0, maxDelay: 0)
        )
    }

    private var location: VaultLocation {
        VaultLocation(endpoint: URL(string: "http://fake-s3.invalid")!, region: "us-east-1", bucket: "fake-bucket", prefix: "vault/", accessKey: "AKIAFAKE")
    }

    /// Device A (this iPhone's extension) and device B (another computer), same bucket.
    private func twoDevices() async throws -> (a: VaultSession, b: VaultSession) {
        let b = try await VaultCreator.create(store: makeStore(), location: location, passphrase: passphrase)
        let a = try await VaultSession.unlock(location: location, passphrase: passphrase, store: makeStore())
        return (a, b)
    }

    private func put(_ session: VaultSession, _ name: String, _ text: String, in dirId: String = "") async throws -> VaultNode {
        let url = scratch.appendingPathComponent(UUID().uuidString)
        try Data(text.utf8).write(to: url)
        return try await session.createOrOverwriteFile(parentDirId: dirId, cleartextName: name, contentsURL: url)
    }

    private func engine(persisted: Bool = true) -> ChangeEngine {
        ChangeEngine(store: ChangeTrackingStore(directory: persisted ? scratch : nil, domain: "cryptomako.ios.test"))
    }

    private func lister(_ session: VaultSession) -> ChangeEngine.Lister {
        { try await session.list(dirId: $0) }
    }

    private func id(_ node: VaultNode) -> String { ItemIdentifier.of(node).rawValue }

    private func unpack(_ result: ChangeEngine.Changes, file: StaticString = #filePath, line: UInt = #line) throws -> (updated: [String: String], deleted: Set<String>, anchor: SyncAnchorToken) {
        guard case .changes(let nodes, let deleted, let anchor) = result else {
            XCTFail("expected changes, got \(result)", file: file, line: line)
            throw XCTSkip("no changes")
        }
        return (Dictionary(uniqueKeysWithValues: nodes.map { (id($0), $0.cleartextName) }), Set(deleted), anchor)
    }

    // MARK: Changes from another device

    func testOtherDeviceAddsDeletesAndRenamesAreReported() async throws {
        let (a, b) = try await twoDevices()
        let keep = try await put(b, "keep.txt", "k")
        let doomed = try await put(b, "doomed.txt", "d")
        let renamed = try await put(b, "old-name.txt", "r")
        let folder = try await b.createDirectory(parentDirId: "", cleartextName: "Docs")

        let identity = try await a.identityFingerprint()
        let changes = engine()
        let listed = try await changes.enumerateItems(dirId: "", identity: identity, epoch: 1, lister: lister(a))
        XCTAssertEqual(Set(listed.map(\.cleartextName)), ["keep.txt", "doomed.txt", "old-name.txt", "Docs"])
        let anchor = changes.currentAnchor(identity: identity, epoch: 1)

        // Device B: add, delete, rename.
        let added = try await put(b, "from-windows.txt", "w")
        try await b.deleteNode(doomed)
        let moved = try await b.moveNode(renamed, toParentDirId: "", newName: "new-name.txt")

        let result = try unpack(try await changes.enumerateChanges(dirId: "", from: anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertEqual(result.updated, [id(added): "from-windows.txt", id(moved): "new-name.txt"])
        XCTAssertEqual(result.deleted, [id(doomed), id(renamed)])
        XCTAssertFalse(result.updated.keys.contains(id(keep)), "unchanged items aren't re-reported")
        XCTAssertFalse(result.updated.keys.contains(id(folder)))
        XCTAssertNotEqual(result.anchor, anchor, "anchor moves when something changed")

        // Same anchor again: nothing new.
        let again = try unpack(try await changes.enumerateChanges(dirId: "", from: result.anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertTrue(again.updated.isEmpty)
        XCTAssertTrue(again.deleted.isEmpty)
        XCTAssertEqual(again.anchor, result.anchor)
    }

    func testOverwriteFromOtherDeviceIsAnUpdate() async throws {
        let (a, b) = try await twoDevices()
        let original = try await put(b, "notes.txt", "v1")
        let identity = try await a.identityFingerprint()
        let changes = engine()
        _ = try await changes.enumerateItems(dirId: "", identity: identity, epoch: 1, lister: lister(a))
        let anchor = changes.currentAnchor(identity: identity, epoch: 1)
        let url = scratch.appendingPathComponent("v2")
        try Data("version two".utf8).write(to: url)
        _ = try await b.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: url, replacing: original)
        let result = try unpack(try await changes.enumerateChanges(dirId: "", from: anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertEqual(result.updated, [id(original): "notes.txt"], "same id, new ETag/size")
        XCTAssertTrue(result.deleted.isEmpty)
    }

    func testWorkingSetCoversEveryListedFolderAndSurvivesExtensionRestart() async throws {
        let (a, b) = try await twoDevices()
        let docs = try await b.createDirectory(parentDirId: "", cleartextName: "Docs")
        let docsId = try XCTUnwrap(docs.dirId)
        let inside = try await put(b, "inside.txt", "i", in: docsId)
        let identity = try await a.identityFingerprint()

        // Extension process #1 lists root and Docs, then dies.
        do {
            let first = engine()
            _ = try await first.enumerateItems(dirId: "", identity: identity, epoch: 3, lister: lister(a))
            _ = try await first.enumerateItems(dirId: docsId, identity: identity, epoch: 3, lister: lister(a))
        }
        let anchor = engine().currentAnchor(identity: identity, epoch: 3)

        // Device B deletes inside Docs and adds at the root.
        try await b.deleteNode(inside)
        let added = try await put(b, "root-new.txt", "n")
        let addedInDocs = try await put(b, "docs-new.txt", "n", in: docsId)

        // Extension process #2: fresh engine reads the persisted snapshots.
        let second = engine()
        XCTAssertEqual(Set(second.trackedFolders), ["", docsId])
        let result = try unpack(try await second.enumerateWorkingSet(from: anchor.data, identity: identity, epoch: 3, lister: lister(a)))
        XCTAssertEqual(result.updated, [id(added): "root-new.txt", id(addedInDocs): "docs-new.txt"])
        XCTAssertEqual(result.deleted, [id(inside)], "deletion is still known after the relaunch")
    }

    func testDeletedFolderReportsItsChildrenGone() async throws {
        let (a, b) = try await twoDevices()
        let docs = try await b.createDirectory(parentDirId: "", cleartextName: "Docs")
        let docsId = try XCTUnwrap(docs.dirId)
        let inside = try await put(b, "inside.txt", "i", in: docsId)
        let identity = try await a.identityFingerprint()
        let changes = engine()
        _ = try await changes.enumerateItems(dirId: "", identity: identity, epoch: 1, lister: lister(a))
        _ = try await changes.enumerateItems(dirId: docsId, identity: identity, epoch: 1, lister: lister(a))
        let anchor = changes.currentAnchor(identity: identity, epoch: 1)
        try await b.deleteNode(docs, recursive: true)
        let result = try unpack(try await changes.enumerateWorkingSet(from: anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertTrue(result.updated.isEmpty)
        XCTAssertEqual(result.deleted, [id(docs), id(inside)])
    }

    // MARK: Anchors that must expire

    func testReplacedVaultExpiresTheAnchorAndForgetsSnapshots() async throws {
        let (a, b) = try await twoDevices()
        _ = try await put(b, "before-wipe.txt", "x")
        let oldIdentity = try await a.identityFingerprint()
        let changes = engine()
        _ = try await changes.enumerateItems(dirId: "", identity: oldIdentity, epoch: 1, lister: lister(a))
        let anchor = changes.currentAnchor(identity: oldIdentity, epoch: 1)

        // Wipe the bucket and create a new vault at the same location (same password).
        fake.reset()
        let fresh = try await VaultCreator.create(store: makeStore(), location: location, passphrase: passphrase)
        _ = try await put(fresh, "after-wipe.txt", "y")
        let reopened = try await VaultSession.unlock(location: location, passphrase: passphrase, store: makeStore())
        let newIdentity = try await reopened.identityFingerprint()
        XCTAssertNotEqual(newIdentity, oldIdentity)

        let result = try await changes.enumerateChanges(dirId: "", from: anchor.data, identity: newIdentity, epoch: 1, lister: lister(reopened))
        XCTAssertEqual(result, .expired(reason: "vault replaced"))
        XCTAssertTrue(changes.trackedFolders.isEmpty, "old vault's snapshots are gone")
        XCTAssertNotEqual(changes.currentAnchor(identity: newIdentity, epoch: 1), anchor)

        // Re-enumeration after the reset serves the new vault only.
        let listed = try await changes.enumerateWorkingSetItems(identity: newIdentity, epoch: 1, lister: lister(reopened))
        XCTAssertEqual(listed.map(\.cleartextName), ["after-wipe.txt"])
    }

    func testIdentityIsStableForTheSameVault() async throws {
        let (a, b) = try await twoDevices()
        _ = try await put(b, "file.txt", "x")
        let first = try await a.identityFingerprint()
        let second = try await b.identityFingerprint()
        XCTAssertEqual(first, second, "file writes don't change the vault identity")
    }

    func testEveryUnlockExpiresOldAnchorsButKeepsSnapshots() async throws {
        let (a, _) = try await twoDevices()
        let identity = try await a.identityFingerprint()
        let changes = engine()
        _ = try await changes.enumerateItems(dirId: "", identity: identity, epoch: 1, lister: lister(a))
        let anchor = changes.currentAnchor(identity: identity, epoch: 1)
        let result = try await changes.enumerateChanges(dirId: "", from: anchor.data, identity: identity, epoch: 2, lister: lister(a))
        XCTAssertEqual(result, .expired(reason: "vault unlocked again"))
        XCTAssertEqual(changes.trackedFolders, [""])
        let next = changes.currentAnchor(identity: identity, epoch: 2)
        XCTAssertNotEqual(next, anchor)
        let quiet = try unpack(try await changes.enumerateChanges(dirId: "", from: next.data, identity: identity, epoch: 2, lister: lister(a)))
        XCTAssertTrue(quiet.updated.isEmpty && quiet.deleted.isEmpty)
    }

    func testUnknownAnchorOrMissingSnapshotExpires() async throws {
        let (a, _) = try await twoDevices()
        let identity = try await a.identityFingerprint()
        let changes = engine()
        // The timestamp anchors builds <= 107 handed out.
        let legacy = Data(String(Date().timeIntervalSince1970).utf8)
        let fromLegacy = try await changes.enumerateChanges(dirId: "", from: legacy, identity: identity, epoch: 1, lister: lister(a))
        XCTAssertEqual(fromLegacy, .expired(reason: "unknown anchor format"))
        let fromLegacyWS = try await changes.enumerateWorkingSet(from: legacy, identity: identity, epoch: 1, lister: lister(a))
        XCTAssertEqual(fromLegacyWS, .expired(reason: "unknown anchor format"))
        let valid = changes.currentAnchor(identity: identity, epoch: 1)
        let noSnapshot = try await changes.enumerateChanges(dirId: "never-listed", from: valid.data, identity: identity, epoch: 1, lister: lister(a))
        XCTAssertEqual(noSnapshot, .expired(reason: "no snapshot for folder"))
    }

    // MARK: Nothing changed = nothing reported, no signal

    func testUnchangedBucketYieldsNoChangesAndNoSignal() async throws {
        let (a, b) = try await twoDevices()
        _ = try await put(b, "a.txt", "a")
        let folder = try await b.createDirectory(parentDirId: "", cleartextName: "F")
        let identity = try await a.identityFingerprint()
        let changes = engine()
        _ = try await changes.enumerateItems(dirId: "", identity: identity, epoch: 1, lister: lister(a))
        let anchor = changes.currentAnchor(identity: identity, epoch: 1)

        let perFolder = try unpack(try await changes.enumerateChanges(dirId: "", from: anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertTrue(perFolder.updated.isEmpty)
        XCTAssertTrue(perFolder.deleted.isEmpty)
        XCTAssertEqual(perFolder.anchor, anchor, "anchor stays put when nothing changed")
        let workingSet = try unpack(try await changes.enumerateWorkingSet(from: anchor.data, identity: identity, epoch: 1, lister: lister(a)))
        XCTAssertTrue(workingSet.updated.isEmpty && workingSet.deleted.isEmpty)

        let probe = RemoteChangeProbe()
        let folders = ["", try XCTUnwrap(folder.dirId)]
        let baseline = try await probe.check(session: a, folders: folders)
        XCTAssertFalse(baseline, "first check is a baseline")
        let gets = fake.count("GET")
        for _ in 0..<3 {
            let changed = try await probe.check(session: a, folders: folders)
            XCTAssertFalse(changed, "no signal when nothing changed")
        }
        XCTAssertLessThanOrEqual(fake.count("GET") - gets, 3 * 6, "poll is a few small requests, no downloads")
        // Navigating into a new folder is not a remote change.
        let navigated = try await probe.check(session: a, folders: folders + ["other"])
        XCTAssertFalse(navigated)
    }

    func testProbeSignalsOnlyWhenTheBucketChanged() async throws {
        let (a, b) = try await twoDevices()
        let folder = try await b.createDirectory(parentDirId: "", cleartextName: "F")
        let dirId = try XCTUnwrap(folder.dirId)
        let probe = RemoteChangeProbe()
        _ = try await probe.check(session: a, folders: [dirId])
        _ = try await put(b, "new.txt", "n", in: dirId)
        let afterAdd = try await probe.check(session: a, folders: [dirId])
        XCTAssertTrue(afterAdd)
        let afterNothing = try await probe.check(session: a, folders: [dirId])
        XCTAssertFalse(afterNothing)
        _ = try await put(b, "root.txt", "r")
        let rootChange = try await probe.check(session: a, folders: [dirId])
        XCTAssertTrue(rootChange, "root is always watched")
    }

    func testAnchorTokenRoundTripAndSnapshotBound() {
        let token = SyncAnchorToken(identity: "abc", epoch: 4, generation: 9)
        XCTAssertEqual(SyncAnchorToken(data: token.data), token)
        XCTAssertNil(SyncAnchorToken(data: Data("garbage".utf8)))
        let store = ChangeTrackingStore(directory: scratch, domain: "bounded")
        store.update { state in
            for i in 0..<(ChangeTrackingStore.maxFolders + 20) {
                state.folders["d\(i)"] = ListingSnapshot(entries: ["x": "y"])
                state.recent.insert("d\(i)", at: 0)
            }
        }
        let reloaded = ChangeTrackingStore(directory: scratch, domain: "bounded").load()
        XCTAssertEqual(reloaded.recent.count, ChangeTrackingStore.maxFolders)
        XCTAssertEqual(reloaded.folders.count, ChangeTrackingStore.maxFolders)
        XCTAssertEqual(reloaded.recent.first, "d\(ChangeTrackingStore.maxFolders + 19)")
    }
}
