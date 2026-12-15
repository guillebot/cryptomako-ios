import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// End-to-end vault flow shared by the in-process FakeS3 suite and the opt-in MinIO suite:
/// create vault → unlock → mkdir/upload/list/read/overwrite/"rename"/delete → key backup → lock → re-unlock.
enum VaultRoundTrip {
    static let password = "integration correct horse"

    /// Every object key under `prefix` (walks the delimiter listing).
    static func allKeys(_ store: any ObjectStore, prefix: String) async throws -> [String] {
        var out: [String] = []
        var pending = [prefix]
        while let p = pending.popLast() {
            let listing = try await store.listImmediate(prefix: p)
            out += listing.objects.map(\.key)
            pending += listing.commonPrefixes
        }
        return out.sorted()
    }

    static func run(store: any ObjectStore, location: VaultLocation, scratch: URL) async throws {
        // Create (write check runs first and leaves nothing behind).
        let created = try await VaultCreator.create(store: store, location: location, passphrase: password)
        XCTAssertEqual(created.config.format, 8)
        let afterCreate = try await allKeys(store, prefix: location.prefix)
        XCTAssertTrue(afterCreate.contains(location.key("vault.cryptomator")))
        XCTAssertTrue(afterCreate.contains(location.key("masterkey.cryptomator")))
        XCTAssertFalse(afterCreate.contains { $0.contains(VaultCreator.writeCheckPrefix) }, "write check cleaned up")
        let probe = try await VaultCreator.probe(store: store, location: location)
        XCTAssertEqual(probe, .existingVault)

        // Wrong password fails closed; right one unlocks.
        do {
            _ = try await VaultSession.unlock(location: location, passphrase: "nope nope nope", store: store)
            XCTFail("wrong password must not unlock")
        } catch {}
        let session = try await VaultSession.unlock(location: location, passphrase: password, store: store)

        // Folder + files (one large enough to span several 32 KiB ciphertext chunks).
        let docs = try await session.createDirectory(parentDirId: "", cleartextName: "Docs")
        let small = scratch.appendingPathComponent("notes.txt")
        try Data("hello vault".utf8).write(to: small)
        let big = scratch.appendingPathComponent("photo.bin")
        var bytes = [UInt8](repeating: 0, count: 200_000)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        try Data(bytes).write(to: big)
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: small)
        _ = try await session.createOrOverwriteFile(parentDirId: docs.dirId ?? "", cleartextName: "photo.bin", contentsURL: big)

        let root = try await session.list(dirId: "").map(\.cleartextName).sorted()
        XCTAssertEqual(root, ["Docs", "notes.txt"])
        let readBig = try await session.cat(cleartextPath: "/Docs/photo.bin")
        XCTAssertEqual(readBig, Data(bytes))
        let v1 = try await session.cat(cleartextPath: "/notes.txt")
        XCTAssertEqual(v1, Data("hello vault".utf8))

        // The bucket only ever sees ciphertext names and contents.
        let raw = try await allKeys(store, prefix: location.prefix)
        for key in raw {
            XCTAssertFalse(key.contains("notes") || key.contains("Docs") || key.contains("photo"), "cleartext leaked in \(key)")
        }

        // Overwrite in place.
        try Data("v2".utf8).write(to: small)
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: small)
        let v2 = try await session.cat(cleartextPath: "/notes.txt")
        XCTAssertEqual(v2, Data("v2".utf8))

        // "Rename" as the app can do it today: copy under the new name, then delete the old one.
        let tmp = scratch.appendingPathComponent("fetch.tmp")
        try await session.fetch(node: try await session.resolveFile(cleartextPath: "/notes.txt"), to: tmp)
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "renamed.txt", contentsURL: tmp)
        try await session.deleteFile(node: try await session.resolveFile(cleartextPath: "/notes.txt"))
        let v3 = try await session.list(dirId: "").map(\.cleartextName).sorted()
        XCTAssertEqual(v3, ["Docs", "renamed.txt"])

        // Key backup straight from the bucket, byte for byte.
        let keyFolder = try await VaultKeyBackup.write(store: store, location: location, vaultName: "IT", into: scratch)
        for name in VaultKeyBackup.fileNames {
            let mine = try Data(contentsOf: keyFolder.appendingPathComponent(name))
            let remote = try await store.getObject(key: location.key(name))
            XCTAssertEqual(mine, remote)
        }

        // Delete file + recursive folder delete.
        try await session.deleteNode(try await session.resolve(cleartextPath: "/renamed.txt"))
        try await session.deleteNode(try await session.resolve(cleartextPath: "/Docs"))
        let v4 = try await session.list(dirId: "").isEmpty
        XCTAssertTrue(v4)

        // "Lock" = drop the session; a fresh unlock sees the same (empty) tree.
        let again = try await VaultSession.unlock(location: location, passphrase: password, store: store)
        let v5 = try await again.list(dirId: "").isEmpty
        XCTAssertTrue(v5)
        let leftover = try await allKeys(store, prefix: location.prefix)
            .filter { !$0.hasSuffix("vault.cryptomator") && !$0.hasSuffix("masterkey.cryptomator") }
        XCTAssertEqual(leftover.count, 1, "only the root dirid.c9r remains: \(leftover)")
    }
}
