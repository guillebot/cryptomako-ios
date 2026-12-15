import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Concurrent edits, conflict copies, rename/move, collisions and dirid.c9r forms.
final class ConflictMoveTests: XCTestCase {
    private func makeVault() async throws -> (InMemoryStore, VaultSession) {
        let store = InMemoryStore(objects: [:])
        let session = try await VaultCreator.create(store: store, location: .local(), passphrase: "longenough")
        return (store, session)
    }

    private func file(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cm-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func text(_ session: VaultSession, _ node: VaultNode) async throws -> String {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("cm-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        try await session.fetch(node: node, to: out)
        return String(decoding: try Data(contentsOf: out), as: UTF8.self)
    }

    private func names(_ session: VaultSession, _ dirId: String = "") async throws -> [String] {
        try await session.list(dirId: dirId).map(\.cleartextName)
    }

    // MARK: Conflict names

    func testConflictNameFormat() {
        let date = ISO8601DateFormatter().date(from: "2026-12-15T22:45:00Z")!
        let ba = TimeZone(identifier: "America/Argentina/Buenos_Aires")!
        XCTAssertEqual(ConflictName.make(for: "report.txt", device: "Guille's iPhone", date: date, timeZone: ba),
                       "report (Conflict from Guille's iPhone 2026-12-15 1945).txt")
        XCTAssertEqual(ConflictName.make(for: "Makefile", device: "iPad", date: date, timeZone: TimeZone(identifier: "UTC")!),
                       "Makefile (Conflict from iPad 2026-12-15 2245)")
        XCTAssertEqual(ConflictName.make(for: "a.tar.gz", device: "x", date: date, timeZone: ba, attempt: 3),
                       "a.tar (Conflict from x 2026-12-15 1945 3).gz")
        XCTAssertEqual(ConflictName.sanitizeDevice("Mac/Book: Pro"), "MacBook Pro")
        XCTAssertEqual(ConflictName.sanitizeDevice(" /: "), "another device")
    }

    func testConflictCopyNeverOverwritesAndCountsUp() async throws {
        let (_, session) = try await makeVault()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try await session.saveConflictCopy(parentDirId: "", originalName: "n.txt", contentsURL: try file("a"), device: "Phone", date: date)
        let second = try await session.saveConflictCopy(parentDirId: "", originalName: "n.txt", contentsURL: try file("b"), device: "Phone", date: date)
        XCTAssertNotEqual(first.cleartextName, second.cleartextName)
        XCTAssertTrue(second.cleartextName.contains(" 2)"), second.cleartextName)
        let firstText = try await text(session, first)
        XCTAssertEqual(firstText, "a")
    }

    // MARK: Conditional writes

    func testCreateWithIfNoneMatchRefusesExistingFile() async throws {
        let (_, session) = try await makeVault()
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "x.txt", contentsURL: try file("1"), condition: .ifNoneMatch)
        do {
            _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "x.txt", contentsURL: try file("2"), condition: .ifNoneMatch)
            XCTFail("second create must not overwrite")
        } catch ObjectStoreError.preconditionFailed {}
        let node = try await session.resolveFile(cleartextPath: "/x.txt")
        let body = try await text(session, node)
        XCTAssertEqual(body, "1")
    }

    func testStaleIfMatchIsRejectedAndCurrentIfMatchWins() async throws {
        let (_, session) = try await makeVault()
        let v1 = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "doc.txt", contentsURL: try file("v1"))
        let listed = try await session.resolveFile(cleartextPath: "/doc.txt")
        let base = try XCTUnwrap(listed.eTag)
        // Someone else edits it.
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "doc.txt", contentsURL: try file("other device"))
        do {
            _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "doc.txt", contentsURL: try file("mine"), condition: .ifMatch(base), replacing: listed)
            XCTFail("stale ETag must not overwrite")
        } catch ObjectStoreError.preconditionFailed {}
        let now = try await session.resolveFile(cleartextPath: "/doc.txt")
        let nowText = try await text(session, now)
        XCTAssertEqual(nowText, "other device")
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "doc.txt", contentsURL: try file("mine"), condition: .ifMatch(try XCTUnwrap(now.eTag)), replacing: now)
        let finalNode = try await session.resolveFile(cleartextPath: "/doc.txt")
        let final = try await text(session, finalNode)
        XCTAssertEqual(final, "mine")
        XCTAssertEqual(v1.cleartextName, "doc.txt")
    }

    // MARK: Collisions

    func testAvailableNameFollowsFilesStyle() async throws {
        let (_, session) = try await makeVault()
        let empty = try await session.availableName("a.txt", in: "")
        XCTAssertEqual(empty, "a.txt")
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "a.txt", contentsURL: try file("1"))
        let second = try await session.availableName("A.TXT", in: "")
        XCTAssertEqual(second, "A 2.TXT", "case-insensitive like APFS")
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "a 2.txt", contentsURL: try file("2"))
        let third = try await session.availableName("a.txt", in: "")
        XCTAssertEqual(third, "a 3.txt")
        _ = try await session.createDirectory(parentDirId: "", cleartextName: "Folder")
        let folder = try await session.availableName("Folder", in: "")
        XCTAssertEqual(folder, "Folder 2")
    }

    func testCreateDirectoryTwiceIsAlreadyExistsAndEnsureReuses() async throws {
        let (store, session) = try await makeVault()
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "A")
        do {
            _ = try await session.createDirectory(parentDirId: "", cleartextName: "A")
            XCTFail("expected alreadyExists")
        } catch VaultError.alreadyExists {}
        do {
            _ = try await session.createDirectory(parentDirId: "", cleartextName: "A", skipExistsCheck: true)
            XCTFail("If-None-Match on dir.c9r must refuse too")
        } catch VaultError.alreadyExists {}
        let ensured = try await session.ensureDirectoryPath("A/B")
        let again = try await session.ensureDirectoryPath("A/B")
        XCTAssertEqual(ensured, again)
        let existingA = try await session.existingDirectoryId(parentDirId: "", cleartextName: "A")
        XCTAssertEqual(existingA, a.dirId)
        XCTAssertEqual(store.objects.keys.filter { $0.hasSuffix("/dir.c9r") }.count, 2)
    }

    // MARK: Rename / move

    func testRenameFileKeepsContentsAndRemovesOldEntry() async throws {
        let (store, session) = try await makeVault()
        let original = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "old.txt", contentsURL: try file("body"))
        let renamed = try await session.moveNode(original, toParentDirId: "", newName: "new.txt")
        XCTAssertNil(store.objects[original.ciphertextKey])
        let listing = try await names(session)
        XCTAssertEqual(listing, ["new.txt"], "no duplicate left behind")
        let body = try await text(session, renamed)
        XCTAssertEqual(body, "body")
        let same = try await session.moveNode(renamed, toParentDirId: "", newName: "new.txt")
        XCTAssertEqual(same.ciphertextKey, renamed.ciphertextKey, "no-op rename")
    }

    func testRenameOntoExistingNameIsRefused() async throws {
        let (_, session) = try await makeVault()
        let a = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "a.txt", contentsURL: try file("a"))
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "b.txt", contentsURL: try file("b"))
        do {
            _ = try await session.moveNode(a, toParentDirId: "", newName: "b.txt")
            XCTFail("expected alreadyExists")
        } catch VaultError.alreadyExists {}
        let listing = try await names(session)
        XCTAssertEqual(listing, ["a.txt", "b.txt"])
    }

    func testMoveFolderMovesOnlyItsMarkerAndKeepsChildren() async throws {
        let (store, session) = try await makeVault()
        let src = try await session.createDirectory(parentDirId: "", cleartextName: "Src")
        let dst = try await session.createDirectory(parentDirId: "", cleartextName: "Dst")
        _ = try await session.createOrOverwriteFile(parentDirId: src.dirId!, cleartextName: "child.txt", contentsURL: try file("c"))
        let objectCount = store.objects.count
        let moved = try await session.moveNode(src, toParentDirId: dst.dirId!, newName: "Renamed")
        XCTAssertEqual(moved.dirId, src.dirId, "the directory id (and so every child key) is unchanged")
        XCTAssertEqual(store.objects.count, objectCount, "one marker moved, nothing copied recursively")
        XCTAssertNil(store.objects[src.ciphertextKey])
        let root = try await names(session)
        XCTAssertEqual(root, ["Dst"])
        let child = try await session.resolve(cleartextPath: "/Dst/Renamed/child.txt")
        let body = try await text(session, child)
        XCTAssertEqual(body, "c")
    }

    func testMovingAFolderIntoItselfIsRefused() async throws {
        let (_, session) = try await makeVault()
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "A")
        let b = try await session.createDirectory(parentDirId: a.dirId!, cleartextName: "B")
        for target in [a.dirId!, b.dirId!] {
            do {
                _ = try await session.moveNode(a, toParentDirId: target, newName: "A")
                XCTFail("moving into own subtree must fail")
            } catch VaultError.moveIntoItself {}
        }
        let root = try await names(session)
        XCTAssertEqual(root, ["A"])
    }

    func testRenameShortenedNameCleansUpNameC9s() async throws {
        let (store, session) = try await makeVault()
        let long = String(repeating: "L", count: 200) + ".txt"
        let node = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: long, contentsURL: try file("long"))
        XCTAssertTrue(node.cipherName.hasSuffix(".c9s"))
        let renamed = try await session.moveNode(node, toParentDirId: "", newName: "short.txt")
        XCTAssertFalse(store.objects.keys.contains { $0.contains(node.cipherName) }, "contents.c9r and name.c9s are both gone")
        let back = try await session.moveNode(renamed, toParentDirId: "", newName: long + "2")
        XCTAssertTrue(back.cipherName.hasSuffix(".c9s"))
        let listing = try await names(session)
        XCTAssertEqual(listing, [long + "2"])
        let body = try await text(session, back)
        XCTAssertEqual(body, "long")
    }

    // MARK: dirid.c9r forms

    func testDirIdBackupReadsEveryForm() async throws {
        let (store, session) = try await makeVault()
        let dir = try await session.createDirectory(parentDirId: "", cleartextName: "D")
        let form = try await session.directoryIdBackup(forDirId: dir.dirId!)
        XCTAssertEqual(form, .encrypted(dir.dirId!), "writers encrypt the id (Cryptomator spec)")
        let prefix0 = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: dir.dirId!)
        store.objects[prefix0 + "dirid.c9r"] = Data(dir.dirId!.utf8)
        let plain = try await session.directoryIdBackup(forDirId: dir.dirId!)
        XCTAssertEqual(plain, .plaintext(dir.dirId!), "older CryptoMako plaintext form still reads")

        let prefix = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: dir.dirId!)
        store.objects[prefix + "dirid.c9r"] = Data()
        let empty = try await session.directoryIdBackup(forDirId: dir.dirId!)
        XCTAssertEqual(empty, .empty)

        // Stock Cryptomator: the id content-encrypted.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cm-dirid-\(UUID().uuidString)")
        let enc = tmp.appendingPathExtension("c9r")
        defer { try? FileManager.default.removeItem(at: tmp); try? FileManager.default.removeItem(at: enc) }
        try Data(dir.dirId!.utf8).write(to: tmp)
        try session.cryptor.encryptContent(from: tmp, to: enc)
        store.objects[prefix + "dirid.c9r"] = try Data(contentsOf: enc)
        let encrypted = try await session.directoryIdBackup(forDirId: dir.dirId!)
        XCTAssertEqual(encrypted, .encrypted(dir.dirId!))

        store.objects[prefix + "dirid.c9r"] = nil
        let missing = try await session.directoryIdBackup(forDirId: dir.dirId!)
        XCTAssertEqual(missing, .missing)
        // Browsing never depends on it.
        let child = try await session.list(dirId: dir.dirId!)
        XCTAssertTrue(child.isEmpty)
    }

    func testCleartextSizeFromCiphertext() async throws {
        XCTAssertEqual(VaultContentSize.cleartext(fromCiphertext: 0), 0)
        XCTAssertEqual(VaultContentSize.cleartext(fromCiphertext: 68), 0)
        let (store, session) = try await makeVault()
        for size in [1, 100, 32 * 1024, 32 * 1024 + 1, 100_000] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("cm-size-\(UUID().uuidString)")
            try Data(repeating: 7, count: size).write(to: url)
            defer { try? FileManager.default.removeItem(at: url) }
            let node = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "s\(size)", contentsURL: url)
            let cipher = Int64(try XCTUnwrap(store.objects[node.ciphertextKey]).count)
            XCTAssertEqual(VaultContentSize.cleartext(fromCiphertext: cipher), Int64(size), "size \(size)")
        }
    }

    // MARK: Policy / explainer

    func testPreconditionFailureIsIsolatedNotFatal() {
        XCTAssertEqual(BackupPutFailurePolicy.classify(ObjectStoreError.preconditionFailed("k")), .isolate)
        XCTAssertTrue(ObjectStoreError.preconditionFailed("k").isPreconditionFailure)
        let msg = S3ErrorExplainer.humanReadable(ObjectStoreError.preconditionFailed("k"), bucket: "b")
        XCTAssertFalse(msg.isEmpty)
    }

    func testNetworkErrorsAreExplained() {
        for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorSecureConnectionFailed] {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            let msg = S3ErrorExplainer.humanReadable(error, bucket: "b")
            XCTAssertFalse(msg.contains("NSURLErrorDomain"), "code \(code): \(msg)")
        }
    }
}

/// App-group shared helpers: unlock marker, Files names, per-vault share inbox.
final class SharedStateTests: XCTestCase {
    func testUnlockMarkerTracksThisBootOnly() throws {
        let suite = "cm-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(AppUnlockMarker.isUnlockedInApp(vaultID: "v", store: defaults))
        AppUnlockMarker.markUnlocked(vaultID: "v", store: defaults)
        XCTAssertTrue(AppUnlockMarker.isUnlockedInApp(vaultID: "v", store: defaults))
        XCTAssertFalse(AppUnlockMarker.isUnlockedInApp(vaultID: "other", store: defaults))
        // A stamp from an earlier boot doesn't count.
        defaults.set(["v": AppUnlockMarker.bootTime - 3600], forKey: "appUnlockedVaults")
        XCTAssertFalse(AppUnlockMarker.isUnlockedInApp(vaultID: "v", store: defaults))
        AppUnlockMarker.markUnlocked(vaultID: "v", store: defaults)
        AppUnlockMarker.clear(vaultID: "v", store: defaults)
        XCTAssertFalse(AppUnlockMarker.isUnlockedInApp(vaultID: "v", store: defaults))
        XCTAssertGreaterThan(AppUnlockMarker.bootTime, 0)
    }

    func testFilesLocationNameRules() {
        XCTAssertNil(FilesLocationName.problem("CryptoMako - Home", others: ["CryptoMako - Work"]))
        XCTAssertNotNil(FilesLocationName.problem("  ", others: []))
        XCTAssertNotNil(FilesLocationName.problem("a/b", others: []))
        XCTAssertNotNil(FilesLocationName.problem("a:b", others: []))
        XCTAssertNotNil(FilesLocationName.problem(".hidden", others: []))
        XCTAssertNotNil(FilesLocationName.problem(String(repeating: "x", count: FilesLocationName.maxLength + 1), others: []))
        XCTAssertNotNil(FilesLocationName.problem("cryptomako - work", others: ["CryptoMako - Work"]))
    }

    func testFilesNameDefaults() {
        var p = VaultProfile(id: "a", name: "Home", settings: VaultSettings())
        XCTAssertEqual(p.filesName, "CryptoMako - Home")
        p.finderName = "Mine"
        XCTAssertEqual(p.filesName, "Mine")
        p.finderName = "   "
        XCTAssertEqual(p.filesName, "CryptoMako - Home", "blank falls back to the default")
        let legacy = VaultProfile(id: "b", name: "Vault", settings: VaultSettings(), usesLegacyStorage: true)
        XCTAssertEqual(legacy.filesName, "CryptoMako - Vault")
        XCTAssertTrue(legacy.staysInFilesWhenAppCloses, "Keep in Files defaults to on")
    }

    func testShareInboxStagesPerVault() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cm-inbox-\(UUID().uuidString)")
        ShareInbox.rootOverride = root
        defer { ShareInbox.rootOverride = nil; try? FileManager.default.removeItem(at: root) }
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).jpg")
        try Data("img".utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }

        let a = try ShareInbox.stage(fileAt: src, preferredName: "photo.jpg", vaultID: "vault-a")
        _ = try ShareInbox.stage(fileAt: src, preferredName: "old.jpg")
        XCTAssertEqual(ShareInbox.listStaged(vaultID: "vault-a").map(\.lastPathComponent), [a.lastPathComponent])
        XCTAssertTrue(ShareInbox.listStaged(vaultID: "vault-b").isEmpty)
        XCTAssertEqual(ShareInbox.listStaged(vaultID: nil).map { String($0.lastPathComponent.dropFirst(37)) }, ["old.jpg"],
                       "unassigned files are only the ones at the root; vault folders aren't listed as files")
        XCTAssertTrue(a.lastPathComponent.hasSuffix("-photo.jpg"))
        XCTAssertNotNil(UUID(uuidString: String(a.lastPathComponent.prefix(36))))
        // A hostile vault id can't escape the inbox.
        let escaped = try ShareInbox.directory(forVault: "../x")
        XCTAssertEqual(escaped.standardizedFileURL, root.standardizedFileURL)
        ShareInbox.remove(a)
        XCTAssertTrue(ShareInbox.listStaged(vaultID: "vault-a").isEmpty)
    }
}
