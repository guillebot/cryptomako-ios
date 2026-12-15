import CryptoMakoS3
import CryptomatorCryptoLib
@testable import CryptoMakoVault
import Foundation
import XCTest

/// dirid.c9r per the Cryptomator spec: encrypted like file content, root = encrypted "",
/// written before dir.c9r; readers accept encrypted, plaintext (<= 36) and empty.
final class DirIdBackupTests: XCTestCase {
    private func makeVault(_ store: any ObjectStore) async throws -> VaultSession {
        try await VaultCreator.create(store: store, location: .local(), passphrase: "longenough")
    }

    /// Decrypts with the normal file-content decryptor (same path as fetch).
    private func decryptAsFileContent(_ data: Data, _ cryptor: Cryptor) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dirid-t-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try data.write(to: dir.appendingPathComponent("c"))
        try cryptor.decryptContent(from: dir.appendingPathComponent("c"), to: dir.appendingPathComponent("p"))
        return try Data(contentsOf: dir.appendingPathComponent("p"))
    }

    private func diridKey(_ session: VaultSession, _ dirId: String) throws -> String {
        try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: dirId) + "dirid.c9r"
    }

    func testSubfolderDirIdIsEncryptedIdBytes() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await makeVault(store)
        let folder = try await session.createDirectory(parentDirId: "", cleartextName: "Docs")
        let id = try XCTUnwrap(folder.dirId)
        let raw = try XCTUnwrap(store.objects[try diridKey(session, id)])
        XCTAssertGreaterThanOrEqual(raw.count, DirIdBackup.minEncryptedSize)
        XCTAssertNil(raw.range(of: Data(id.utf8)), "the id never appears in plaintext")
        XCTAssertEqual(try decryptAsFileContent(raw, session.cryptor), Data(id.utf8), "decrypts to the ASCII id")
        // dir.c9r is unchanged: plaintext id.
        XCTAssertEqual(store.objects[folder.ciphertextKey], Data(id.utf8))
        // Nested (shortened name) folders too.
        let long = try await session.createDirectory(parentDirId: id, cleartextName: String(repeating: "n", count: 200))
        let longRaw = try XCTUnwrap(store.objects[try diridKey(session, long.dirId!)])
        XCTAssertEqual(try decryptAsFileContent(longRaw, session.cryptor), Data(long.dirId!.utf8))
    }

    func testRootDirIdIsEncryptedEmptyFile() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await makeVault(store)
        let raw = try XCTUnwrap(store.objects[try diridKey(session, "")])
        XCTAssertEqual(raw.count, DirIdBackup.minEncryptedSize, "header only: encrypted empty content")
        XCTAssertEqual(try decryptAsFileContent(raw, session.cryptor), Data())
        let form = try await session.directoryIdBackup(forDirId: "")
        XCTAssertEqual(form, .encrypted(""))
    }

    func testFixtureGeneratorWritesEncryptedDirIds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dirid-fx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try VaultFixture.create(at: root, passphrase: "pw")
        let session = try await VaultSession.unlock(location: .local(), passphrase: "pw", store: DirectoryObjectStore(root: root))
        let rootForm = try await session.directoryIdBackup(forDirId: "")
        XCTAssertEqual(rootForm, .encrypted(""))
        for dir in try await session.list(dirId: "") where dir.kind == .directory {
            let form = try await session.directoryIdBackup(forDirId: dir.dirId!)
            XCTAssertEqual(form, .encrypted(dir.dirId!))
        }
    }

    func testReaderAcceptsTheThreeFormsAndRejectsTheRest() async throws {
        let session = try await makeVault(InMemoryStore(objects: [:]))
        let c = session.cryptor
        let uuid = "0B5F3A6E-1C2D-4E8F-9A0B-1C2D3E4F5A6B"
        XCTAssertEqual(DirIdBackup.read(Data(), cryptor: c), .empty)
        XCTAssertEqual(DirIdBackup.read(Data(uuid.utf8), cryptor: c), .plaintext(uuid))
        XCTAssertEqual(DirIdBackup.read(try DirIdBackup.encrypt(dirId: uuid, cryptor: c), cryptor: c), .encrypted(uuid))
        XCTAssertEqual(DirIdBackup.read(try DirIdBackup.encrypt(dirId: "", cryptor: c), cryptor: c), .encrypted(""))
        // Rejected: ids over 36 chars (either form), non-ASCII, garbage, another vault's key.
        XCTAssertEqual(DirIdBackup.read(try DirIdBackup.encrypt(dirId: uuid + "X", cryptor: c), cryptor: c), .unreadable)
        XCTAssertEqual(DirIdBackup.read(Data((uuid + "X").utf8), cryptor: c), .unreadable)
        XCTAssertEqual(DirIdBackup.read(Data("caf\u{e9}".utf8), cryptor: c), .unreadable)
        XCTAssertEqual(DirIdBackup.read(Data(repeating: 0xAB, count: 100), cryptor: c), .unreadable)
        let other = try await makeVault(InMemoryStore(objects: [:]))
        XCTAssertEqual(DirIdBackup.read(try DirIdBackup.encrypt(dirId: uuid, cryptor: other.cryptor), cryptor: c), .unreadable)
    }

    func testListingsIgnoreDirIdInEveryForm() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await makeVault(store)
        let folder = try await session.createDirectory(parentDirId: "", cleartextName: "F")
        let key = try diridKey(session, folder.dirId!)
        for data in [Data(), Data(folder.dirId!.utf8), Data(repeating: 1, count: 90), try DirIdBackup.encrypt(dirId: folder.dirId!, cryptor: session.cryptor)] {
            store.objects[key] = data
            let children = try await session.list(dirId: folder.dirId!)
            XCTAssertTrue(children.isEmpty)
        }
        store.objects[key] = nil
        let stillBrowsable = try await session.resolve(cleartextPath: "/F")
        XCTAssertEqual(stillBrowsable.dirId, folder.dirId, "dirid.c9r is recovery only")
    }

    // MARK: Upload order and cleanup

    func testDirIdIsWrittenBeforeDirC9rAndCleanedUpOnFailure() async throws {
        let inner = InMemoryStore(objects: [:])
        let store = RecordingStore(inner)
        let session = try await makeVault(store)
        store.puts = []
        let ok = try await session.createDirectory(parentDirId: "", cleartextName: "Ordered")
        let diridIndex = try XCTUnwrap(store.puts.firstIndex { $0.hasSuffix("/dirid.c9r") })
        let markerIndex = try XCTUnwrap(store.puts.firstIndex { $0 == ok.ciphertextKey })
        XCTAssertLessThan(diridIndex, markerIndex, "dirid.c9r first, dir.c9r (which makes it visible) last")

        // dir.c9r fails -> the fresh dirid.c9r is removed, nothing visible.
        store.failSuffix = "/dir.c9r"
        let before = Set(inner.objects.keys)
        do {
            _ = try await session.createDirectory(parentDirId: "", cleartextName: "Broken")
            XCTFail("expected failure")
        } catch {}
        XCTAssertEqual(Set(inner.objects.keys), before, "no leftovers after a failed dir.c9r")

        // dirid.c9r fails -> dir.c9r is never written.
        store.failSuffix = "/dirid.c9r"
        do {
            _ = try await session.createDirectory(parentDirId: "", cleartextName: "Broken2")
            XCTFail("expected failure")
        } catch {}
        XCTAssertEqual(Set(inner.objects.keys), before)
        store.failSuffix = nil
        let names = try await session.list(dirId: "").map(\.cleartextName)
        XCTAssertEqual(names, ["Ordered"])
    }

    func testFolderMoveKeepsTheEncryptedBackup() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await makeVault(store)
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "A")
        let b = try await session.createDirectory(parentDirId: "", cleartextName: "B")
        let before = store.objects[try diridKey(session, a.dirId!)]
        _ = try await session.moveNode(a, toParentDirId: b.dirId!, newName: "A2")
        XCTAssertEqual(store.objects[try diridKey(session, a.dirId!)], before, "the id doesn't change, so neither does its backup")
        let form = try await session.directoryIdBackup(forDirId: a.dirId!)
        XCTAssertEqual(form, .encrypted(a.dirId!))
    }
}

/// Records PUT order and can fail PUTs for keys with a given suffix.
final class RecordingStore: ObjectStore, @unchecked Sendable {
    private let inner: InMemoryStore
    private let lock = NSLock()
    private var _puts: [String] = []
    private var _failSuffix: String?
    var puts: [String] { get { lock.withLock { _puts } } set { lock.withLock { _puts = newValue } } }
    var failSuffix: String? { get { lock.withLock { _failSuffix } } set { lock.withLock { _failSuffix = newValue } } }

    init(_ inner: InMemoryStore) { self.inner = inner }

    private func record(_ key: String) throws {
        if let suffix = failSuffix, key.hasSuffix(suffix) { throw ObjectStoreError.unavailable("injected failure for \(key)") }
        lock.withLock { _puts.append(key) }
    }

    func getObject(key: String) async throws -> Data { try await inner.getObject(key: key) }
    func getObject(key: String, to fileURL: URL) async throws { try await inner.getObject(key: key, to: fileURL) }
    func headObject(key: String) async throws -> ListedObject { try await inner.headObject(key: key) }
    func listImmediate(prefix: String) async throws -> PrefixListing { try await inner.listImmediate(prefix: prefix) }
    func putObject(key: String, data: Data) async throws { try record(key); try await inner.putObject(key: key, data: data) }
    func deleteObject(key: String) async throws { try await inner.deleteObject(key: key) }
}
