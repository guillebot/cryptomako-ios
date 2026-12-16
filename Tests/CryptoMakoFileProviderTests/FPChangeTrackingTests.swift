import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import XCTest

@testable import CryptoMakoFileProviderKit

/// enumerateChanges / currentSyncAnchor through the extension's enumerators: another
/// device changes the bucket, and the extension must report exactly that, or expire the
/// anchor when it can't answer (never "no changes" from a stale anchor).
final class FPChangeTrackingTests: XCTestCase {
    private var h: FPHarness!

    override func setUp() async throws {
        h = try await FPHarness.make()
    }

    override func tearDown() async throws {
        XCTAssertEqual(h?.extraCompletions.value ?? 0, 0, "a completion handler ran more than once")
        h?.cleanUp()
    }

    private func expectExpired(_ id: NSFileProviderItemIdentifier = .rootContainer, from anchor: NSFileProviderSyncAnchor,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await h.changes(id, from: anchor)
            XCTFail("expected syncAnchorExpired", file: file, line: line)
        } catch {
            XCTAssertFPError(error, .syncAnchorExpired, file: file, line: line)
        }
    }

    func testAnchorIsNilUntilTheFirstEnumerationThenDecodes() async throws {
        let before = try await h.anchor()
        XCTAssertNil(before, "no anchor before this process has seen the vault")
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        let token = try XCTUnwrap(SyncAnchorToken(data: anchor.rawValue))
        XCTAssertEqual(token.epoch, 0)
        XCTAssertEqual(token, SyncAnchorToken(data: token.data), "encode/decode round trip")
        let wsAnchor = try await h.requireAnchor(.workingSet)
        XCTAssertEqual(SyncAnchorToken(data: wsAnchor.rawValue), token, "working set shares the domain anchor")
        XCTAssertNil(SyncAnchorToken(data: Data("not json".utf8)))
    }

    func testNoChangesWhenNothingHappened() async throws {
        try await h.putFile("a.txt", "a")
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        let batch = try await h.changes(from: anchor)
        XCTAssertTrue(batch.updated.isEmpty)
        XCTAssertTrue(batch.deleted.isEmpty)
        XCTAssertFalse(batch.moreComing)
    }

    func testReportsAddDeleteRenameAndModifyFromAnotherDevice() async throws {
        let keep = try await h.putFile("keep.txt", "v1")
        let gone = try await h.putFile("gone.txt", "bye")
        let old = try await h.putFile("old-name.txt", "same")
        let folder = try await h.mkdir("Folder")
        _ = try await h.list()
        var anchor = try await h.requireAnchor()

        let other = try await h.otherDevice()
        try await h.putFile("new.txt", "fresh", via: other)
        try await other.deleteFile(node: gone)
        let renamed = try await other.moveNode(old, toParentDirId: "", newName: "new-name.txt")
        let modified = try await other.createOrOverwriteFile(parentDirId: "", cleartextName: "keep.txt",
                                                             contentsURL: h.tempFile("v2 longer"), condition: .none, replacing: keep)
        let renamedFolder = try await other.moveNode(folder, toParentDirId: "", newName: "Folder Renamed")

        let batch = try await h.changes(from: anchor)
        XCTAssertEqual(batch.updatedNames, ["Folder Renamed", "keep.txt", "new-name.txt", "new.txt"])
        let deleted = Set(batch.deleted.map(\.rawValue))
        XCTAssertEqual(deleted, [ItemIdentifier.of(gone).rawValue, ItemIdentifier.of(old).rawValue])
        XCTAssertTrue(batch.updated.contains { $0.itemIdentifier.rawValue == ItemIdentifier.of(renamed).rawValue })
        let keepItem = try XCTUnwrap(batch.updated.first { $0.filename == "keep.txt" })
        XCTAssertEqual(keepItem.itemIdentifier.rawValue, ItemIdentifier.of(keep).rawValue, "a content edit keeps the file id")
        XCTAssertEqual(FileProviderExtension.eTag(from: keepItem.itemVersion!), modified.eTag)
        let folderItem = try XCTUnwrap(batch.updated.first { $0.filename == "Folder Renamed" })
        XCTAssertEqual(folderItem.itemIdentifier.rawValue, ItemIdentifier.of(renamedFolder).rawValue)
        XCTAssertEqual(folderItem.itemIdentifier, ItemID.directory(dirId: folder.dirId!, parentDirId: ""), "folder rename in place keeps its id")

        anchor = batch.anchor
        let quiet = try await h.changes(from: anchor)
        XCTAssertTrue(quiet.updated.isEmpty && quiet.deleted.isEmpty, "changes are reported once")
        XCTAssertNotEqual(SyncAnchorToken(data: batch.anchor.rawValue)?.generation, nil)
    }

    func testChangesInsideANestedFolder() async throws {
        let a = try await h.mkdir("a")
        let b = try await h.mkdir("b", in: a.dirId!)
        let aID = ItemID.directory(dirId: a.dirId!, parentDirId: "")
        let bID = ItemID.directory(dirId: b.dirId!, parentDirId: a.dirId!)
        _ = try await h.list()
        _ = try await h.list(aID)
        _ = try await h.list(bID)
        let anchor = try await h.requireAnchor()
        let other = try await h.otherDevice()
        // The working set picks up a change in any folder Files has seen (that's what
        // signalEnumerator(.workingSet) asks for), with the exact parent id.
        try await h.putFile("deep1.txt", "x", in: b.dirId!, via: other)
        let ws = try await h.changes(.workingSet, from: anchor)
        XCTAssertEqual(ws.updatedNames, ["deep1.txt"])
        XCTAssertEqual(ws.updated.first?.parentItemIdentifier, bID)
        // The folder's own enumerator reports the next change.
        try await h.putFile("deep2.txt", "y", in: b.dirId!, via: other)
        let batch = try await h.changes(bID, from: ws.anchor)
        XCTAssertEqual(batch.updatedNames, ["deep2.txt"])
        XCTAssertEqual(batch.updated.first?.parentItemIdentifier, bID)
        // A deleted folder shows up in the working set as deleted.
        try await other.deleteNode(try await other.list(dirId: a.dirId!).first { $0.cleartextName == "b" }!, recursive: true)
        let gone = try await h.changes(.workingSet, from: batch.anchor)
        XCTAssertTrue(gone.deleted.map(\.rawValue).contains(bID.rawValue), "\(gone.deleted)")
    }

    func testExpiresWithoutASnapshot() async throws {
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        // Same vault, but this folder was never enumerated: no snapshot to diff against.
        let folder = try await h.mkdir("Never listed")
        await expectExpired(ItemID.directory(dirId: folder.dirId!, parentDirId: ""), from: anchor)
    }

    func testExpiresForAForeignOrGarbageAnchor() async throws {
        _ = try await h.list()
        await expectExpired(from: NSFileProviderSyncAnchor(SyncAnchorToken(identity: "another-vault", epoch: 0, generation: 1).data))
        await expectExpired(from: NSFileProviderSyncAnchor(Data("garbage".utf8)))
        await expectExpired(.workingSet, from: NSFileProviderSyncAnchor(Data("garbage".utf8)))
        let anchor = try await h.requireAnchor()
        let token = try XCTUnwrap(SyncAnchorToken(data: anchor.rawValue))
        await expectExpired(from: NSFileProviderSyncAnchor(SyncAnchorToken(identity: token.identity, epoch: token.epoch + 1, generation: token.generation).data))
    }

    func testExpiresAfterANewUnlockInTheApp() async throws {
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        AppUnlockMarker.markUnlocked(vaultID: h.vaultID, store: h.defaults)
        await expectExpired(from: anchor)
        // After re-enumerating, the new anchor carries the new epoch and works.
        _ = try await h.list()
        let fresh = try await h.requireAnchor()
        XCTAssertEqual(SyncAnchorToken(data: fresh.rawValue)?.epoch, 1)
        _ = try await h.changes(from: fresh)
    }

    func testExpiresAndReunlocksWhenTheVaultWasReplaced() async throws {
        try await h.putFile("old.txt", "old vault")
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        XCTAssertEqual(h.unlockCount.value, 1)

        // Someone wiped the location and created a new vault there.
        for key in h.fpStore.keys { h.fpStore.set(nil, key: key) }
        let replacement = try await VaultCreator.create(store: h.store, location: h.location, passphrase: FPHarness.passphrase)
        h.sessionBox.value = replacement
        await expectExpired(from: anchor)
        XCTAssertEqual(h.unlockCount.value, 2, "the old masterkey's session is dropped and the vault unlocked again")
        let names = try await h.names()
        XCTAssertEqual(names, [])
    }

    func testVaultIdentityIsRereadAtMostEvery15SecondsForListings() async throws {
        let reads = Box(0)
        h.fpStore.failWhen = { _, key in
            if key.hasSuffix("masterkey.cryptomator") { reads.value += 1 }
            return nil
        }
        _ = try await h.list()
        XCTAssertEqual(reads.value, 1)
        h.clock.value += 10
        _ = try await h.list()
        XCTAssertEqual(reads.value, 1, "within 15 s the cached identity is used")
        h.clock.value += 6
        _ = try await h.list()
        XCTAssertEqual(reads.value, 2, "after 15 s it is read again")
        let anchor = try await h.requireAnchor()
        _ = try await h.changes(from: anchor)
        XCTAssertEqual(reads.value, 3, "change enumeration always re-reads it")
    }

    func testPersistedSnapshotsHoldNoCleartextNames() async throws {
        let folder = try await h.mkdir("Secret Plans 2027")
        try await h.putFile("diary-of-guille.txt", "private", in: folder.dirId!)
        try await h.putFile("bank statement.pdf", "money")
        _ = try await h.list()
        _ = try await h.list(ItemID.directory(dirId: folder.dirId!, parentDirId: ""))
        _ = try await h.list(.workingSet)
        let dir = h.scratch.appendingPathComponent("changes")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1, "one snapshot file per domain")
        let text = try String(contentsOf: files[0], encoding: .utf8)
        for secret in ["Secret Plans 2027", "Secret%20Plans", "diary-of-guille", "bank statement", "money", "private"] {
            XCTAssertFalse(text.contains(secret), "snapshot leaks \(secret)")
        }
        XCTAssertTrue(text.contains(ListingSnapshot.hashedName("Secret Plans 2027")), "folder names are stored hashed")
        // A new extension process reads the same snapshot: anchors survive relaunches.
        let anchor = try await h.requireAnchor()
        h.rebuild()
        _ = try await h.list() // re-learn the identity in the new process
        let batch = try await h.changes(from: anchor)
        XCTAssertTrue(batch.updated.isEmpty && batch.deleted.isEmpty)
    }

    func testRenameThroughFilesRetiresTheOldIdentifier() async throws {
        let file = try await h.createFile("draft.txt", "text")
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        let renamed = try await h.modify(TemplateItem.moved(file, name: "final.txt"), base: file.itemVersion, fields: [.filename])
        XCTAssertEqual(renamed.itemIdentifier, file.itemIdentifier, "the system keeps the id it asked about")
        XCTAssertEqual(renamed.filename, "final.txt")
        let batch = try await h.changes(from: anchor)
        XCTAssertEqual(batch.deleted.map(\.rawValue), [file.itemIdentifier.rawValue], "old id retired")
        XCTAssertEqual(batch.updatedNames, ["final.txt"])
        XCTAssertNotEqual(batch.updated[0].itemIdentifier, file.itemIdentifier, "file ids embed the encrypted name")
        XCTAssertGreaterThan(h.signals.value, 0, "Files is asked to re-enumerate")
    }

    func testEnumerationFailsClosedWhenLockedOrS3Fails() async throws {
        _ = try await h.list()
        let anchor = try await h.requireAnchor()
        h.fpStore.failWhen = { op, _ in op == "list" ? ObjectStoreError.accessDenied("403") : nil }
        do { _ = try await h.list(); XCTFail("listing must fail") } catch {}
        do { _ = try await h.changes(from: anchor); XCTFail("changes must fail") } catch {}
        do { _ = try await h.list(.workingSet); XCTFail("working set must fail") } catch {}
        do { _ = try await h.changes(.workingSet, from: anchor); XCTFail("working set changes must fail") } catch {}
        h.fpStore.failWhen = nil

        h.sessionBox.value = nil
        h.rebuild()
        await expectFPError(.notAuthenticated) { try await self.h.list() }
        await expectFPError(.notAuthenticated) { try await self.h.changes(from: anchor) }
        await expectFPError(.notAuthenticated) { try await self.h.list(.workingSet) }
        let locked = try await h.anchor()
        XCTAssertNil(locked, "a locked vault hands out no anchor")
    }
}

