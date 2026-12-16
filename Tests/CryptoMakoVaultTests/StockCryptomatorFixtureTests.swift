import CryptoMakoS3
import CryptomatorCryptoLib
@testable import CryptoMakoVault
import Foundation
import XCTest

/// fixtures/interop/cryptomator: a vault written by stock Cryptomator (cryptofs 2.13.0,
/// cryptolib 2.4.0), copied from github.com/guillebot/cryptomako fixtures/interop.
final class StockCryptomatorFixtureTests: XCTestCase {
    static let vaultURL = InteropFixtureTests.root.appendingPathComponent("cryptomator/vault")
    static let longFile = "/" + String(repeating: "long-name-", count: 18) + "end.txt"
    static let longDir = "/" + String(repeating: "long-dir-", count: 20) + "end"
    static let files: [String: Data] = [
        "/hello.txt": Data("hello cryptomako\n".utf8),
        "/café résumé.txt": Data("accents\n".utf8),
        "/notes/todo.md": Data("buy milk\nwalk the dog\n".utf8),
        longFile: Data("long\n".utf8),
        "/empty.txt": Data(),
    ]
    static let dirs: Set<String> = ["/notes", "/notes/deeper", longDir]

    private func unlock() async throws -> VaultSession {
        let password = try String(contentsOf: InteropFixtureTests.root.appendingPathComponent("cryptomator/PASSWORD.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return try await VaultSession.unlock(location: .local(), passphrase: password, store: DirectoryObjectStore(root: Self.vaultURL))
    }

    func testUnlocksAndListsTheFullTreeByteExact() async throws {
        let session = try await unlock()
        XCTAssertEqual(session.config.format, 8)
        let listed = try await session.listRecursive(at: "/", maxEntries: 100)
        let files = Set(listed.filter { $0.1.kind == .file }.map(\.0))
        let dirs = Set(listed.filter { $0.1.kind == .directory }.map { $0.0.hasSuffix("/") ? String($0.0.dropLast()) : $0.0 })
        XCTAssertEqual(files, Set(Self.files.keys))
        XCTAssertEqual(dirs, Self.dirs)
        for (path, expected) in Self.files {
            let data = try await session.cat(cleartextPath: path)
            XCTAssertEqual(data, expected, path)
            let node = try await session.resolveFile(cleartextPath: path)
            XCTAssertEqual(VaultContentSize.cleartext(fromCiphertext: node.size ?? -1), Int64(expected.count), "size of \(path)")
        }
        let deeper = try await session.resolve(cleartextPath: "/notes/deeper")
        let deeperChildren = try await session.list(dirId: deeper.dirId!)
        XCTAssertTrue(deeperChildren.isEmpty)
        let longDir = try await session.resolve(cleartextPath: Self.longDir)
        XCTAssertTrue(longDir.cipherName.hasSuffix("=.c9s"), "stock pads the .c9s folder name: \(longDir.cipherName)")
    }

    func testEveryDirIdBackupReadsIncludingThe96ByteRoot() async throws {
        let session = try await unlock()
        let rootKey = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: "") + "dirid.c9r"
        let rootRaw = try Data(contentsOf: Self.vaultURL.appendingPathComponent(rootKey))
        XCTAssertEqual(rootRaw.count, 96, "header + one empty chunk")
        let root = try await session.directoryIdBackup(forDirId: "")
        XCTAssertEqual(root, .encrypted(""))
        var checked = 1
        var pending = [""]
        while let dirId = pending.popLast() {
            for dir in try await session.list(dirId: dirId) where dir.kind == .directory {
                let id = try XCTUnwrap(dir.dirId)
                let form = try await session.directoryIdBackup(forDirId: id)
                XCTAssertEqual(form, .encrypted(id), dir.cleartextName)
                let raw = try Data(contentsOf: Self.vaultURL.appendingPathComponent(
                    try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: id) + "dirid.c9r"))
                XCTAssertEqual(raw.count, 132)
                checked += 1
                pending.append(id)
            }
        }
        XCTAssertEqual(checked, 4, "root + notes + notes/deeper + long folder")
    }

    /// A ciphertext ending with an empty chunk (stock's root dirid.c9r) decrypts to empty
    /// content through the same path the app uses to open files.
    func testFileEndingWithAnEmptyChunkDecrypts() async throws {
        let session = try await unlock()
        let rootKey = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: "") + "dirid.c9r"
        let node = VaultNode(cleartextName: "dirid", kind: .file, cipherName: "dirid.c9r", parentDirId: "", dirId: nil,
                             ciphertextKey: rootKey, size: 96, eTag: nil)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("stock-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        try await session.fetch(node: node, to: out)
        XCTAssertEqual(try Data(contentsOf: out), Data())
        XCTAssertEqual(VaultContentSize.cleartext(fromCiphertext: 96), 0)
        // Stock's own empty file is header only, like iOS writes.
        let empty = try await session.resolveFile(cleartextPath: "/empty.txt")
        XCTAssertEqual(empty.size, 68)
    }

    /// iOS writes empty content as a bare 68-byte header (cryptolib-swift), which is what
    /// stock writes for empty files; stock's 96-byte root dirid.c9r comes from its
    /// DirectoryIdBackup channel. Both decrypt everywhere, so iOS keeps 68.
    func testIOSEmptyContentMatchesStockEmptyFile() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await VaultCreator.create(store: store, location: .local(), passphrase: "longenough")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString)")
        try Data().write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let node = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "empty.txt", contentsURL: url)
        XCTAssertEqual(store.objects[node.ciphertextKey]?.count, 68)
        let rootKey = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: "") + "dirid.c9r"
        XCTAssertEqual(store.objects[rootKey]?.count, 68)
    }
}
