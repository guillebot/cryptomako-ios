import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Vault Trash against the real S3ObjectStore and the in-process FakeS3, matching
/// CryptoMako for Mac (moveToVaultTrash).
final class FakeS3TrashTests: XCTestCase {
    private var scratch: URL!
    private let fake = FakeS3.shared

    override func setUpWithError() throws {
        fake.reset()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-trash-\(UUID().uuidString)")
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
            session: FakeS3.session()
        )
    }

    private var location: VaultLocation {
        VaultLocation(endpoint: URL(string: "http://fake-s3.invalid")!, region: "us-east-1", bucket: "fake-bucket", prefix: "vault/", accessKey: "AKIAFAKE")
    }

    private func file(_ text: String) throws -> URL {
        let url = scratch.appendingPathComponent("in-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        return url
    }

    private func text(_ session: VaultSession, _ node: VaultNode) async throws -> String {
        let out = scratch.appendingPathComponent("out-\(UUID().uuidString)")
        try await session.fetch(node: node, to: out)
        return String(decoding: try Data(contentsOf: out), as: UTF8.self)
    }

    private func names(_ session: VaultSession, _ dirId: String = "") async throws -> [String] {
        try await session.list(dirId: dirId).map(\.cleartextName).sorted()
    }

    private func node(_ session: VaultSession, _ name: String, in dirId: String = "") async throws -> VaultNode {
        let found = try await session.list(dirId: dirId).first { $0.cleartextName == name }
        return try XCTUnwrap(found)
    }

    private func keys(_ store: S3ObjectStore) async throws -> [String] {
        try await VaultRoundTrip.allKeys(store, prefix: "vault/")
    }

    func testNumberedNamesMatchMacRule() {
        XCTAssertEqual(ConflictName.numbered("report.final.pdf", 2), "report.final 2.pdf")
        XCTAssertEqual(ConflictName.numbered("README", 3), "README 3")
        XCTAssertEqual(ConflictName.numbered(".bashrc", 2), ".bashrc 2")
        XCTAssertEqual(ConflictName.numbered("archive.tar.gz", 4), "archive.tar 4.gz")
    }

    func testTrashCreatesFolderAndMovesFileWithoutTouchingContents() async throws {
        let store = makeStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        let docs = try await session.createDirectory(parentDirId: "", cleartextName: "Docs")
        let docsId = try XCTUnwrap(docs.dirId)
        let note = try await session.createOrOverwriteFile(parentDirId: docsId, cleartextName: "note.txt", contentsURL: try file("hello"))
        let cipherBefore = try XCTUnwrap(fake.object(note.ciphertextKey))
        let before = try await keys(store)
        let rootBeforeTrash = try await session.vaultTrashId()
        XCTAssertNil(rootBeforeTrash, "no trash folder until something is trashed")

        let outcome = try await session.trashOrDelete(note)
        XCTAssertEqual(outcome, .movedToTrash)

        let trashIdMaybe1 = try await session.vaultTrashId()
        let trashId = try XCTUnwrap(trashIdMaybe1)
        let v1 = try await names(session)
        XCTAssertEqual(v1, ["CryptoMako Trash", "Docs"])
        let v2 = try await names(session, docsId)
        XCTAssertEqual(v2, [])
        let trashed = try await node(session, "note.txt", in: trashId)
        let v3 = try await text(session, trashed)
        XCTAssertEqual(v3, "hello")
        XCTAssertEqual(fake.object(trashed.ciphertextKey), cipherBefore, "ciphertext copied as-is")
        // Only the trash folder's markers were added; the file's object moved, nothing else removed.
        let after = try await keys(store)
        XCTAssertEqual(after.count, before.count + 2, "dir.c9r + dirid.c9r of the trash folder")
        XCTAssertNil(fake.object(note.ciphertextKey))
    }

    func testTrashFolderMovesOnlyItsMarkerAndKeepsChildren() async throws {
        let store = makeStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        let photos = try await session.createDirectory(parentDirId: "", cleartextName: "Photos")
        let photosId = try XCTUnwrap(photos.dirId)
        let sub = try await session.createDirectory(parentDirId: photosId, cleartextName: "2026")
        _ = try await session.createOrOverwriteFile(parentDirId: try XCTUnwrap(sub.dirId), cleartextName: "a.jpg", contentsURL: try file("jpg"))
        let before = try await keys(store)

        let v4 = try await session.trashOrDelete(photos)
        XCTAssertEqual(v4, .movedToTrash)

        let trashIdMaybe2 = try await session.vaultTrashId()
        let trashId = try XCTUnwrap(trashIdMaybe2)
        let moved = try await node(session, "Photos", in: trashId)
        XCTAssertEqual(moved.dirId, photosId, "same folder ID")
        let v5 = try await names(session)
        XCTAssertEqual(v5, ["CryptoMako Trash"])
        let deep = try await session.resolve(cleartextPath: "/CryptoMako Trash/Photos/2026/a.jpg")
        let v6 = try await text(session, deep)
        XCTAssertEqual(v6, "jpg")
        let after = try await keys(store)
        XCTAssertEqual(after.count, before.count + 2, "folder marker moved; trash folder added; contents untouched")
        XCTAssertNil(fake.object(photos.ciphertextKey))
    }

    func testClashInTrashIsNumberedBeforeTheExtension() async throws {
        let store = makeStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "A")
        let b = try await session.createDirectory(parentDirId: "", cleartextName: "B")
        for (dir, body) in [(a, "from A"), (b, "from B")] {
            let f = try await session.createOrOverwriteFile(parentDirId: try XCTUnwrap(dir.dirId), cleartextName: "report.pdf", contentsURL: try file(body))
            try await session.trashOrDelete(f)
        }
        let c = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "report.pdf", contentsURL: try file("from root"))
        try await session.trashOrDelete(c)
        let folder = try await session.createDirectory(parentDirId: try XCTUnwrap(a.dirId), cleartextName: "Sub")
        try await session.trashOrDelete(folder)
        let folder2 = try await session.createDirectory(parentDirId: try XCTUnwrap(b.dirId), cleartextName: "Sub")
        try await session.trashOrDelete(folder2)

        let trashIdMaybe3 = try await session.vaultTrashId()
        let trashId = try XCTUnwrap(trashIdMaybe3)
        let v7 = try await names(session, trashId)
        XCTAssertEqual(v7, ["Sub", "Sub 2", "report 2.pdf", "report 3.pdf", "report.pdf"])
        let v8 = try await text(session, try await node(session, "report.pdf", in: trashId))
        XCTAssertEqual(v8, "from A")
        let v9 = try await text(session, try await node(session, "report 2.pdf", in: trashId))
        XCTAssertEqual(v9, "from B")
        let v10 = try await text(session, try await node(session, "report 3.pdf", in: trashId))
        XCTAssertEqual(v10, "from root")
    }

    func testDeleteInsideTrashOrOfTrashFolderIsPermanent() async throws {
        let store = makeStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        let top = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "top.txt", contentsURL: try file("t"))
        try await session.trashOrDelete(top)
        let folder = try await session.createDirectory(parentDirId: "", cleartextName: "Folder")
        _ = try await session.createOrOverwriteFile(parentDirId: try XCTUnwrap(folder.dirId), cleartextName: "inner.txt", contentsURL: try file("i"))
        try await session.trashOrDelete(folder)
        let trashIdMaybe4 = try await session.vaultTrashId()
        let trashId = try XCTUnwrap(trashIdMaybe4)

        // A file directly in the trash.
        let t = try await node(session, "top.txt", in: trashId)
        let inTrashTop = try await session.isInVaultTrash(t)
        XCTAssertTrue(inTrashTop)
        let v11 = try await session.trashOrDelete(t)
        XCTAssertEqual(v11, .deletedPermanently)
        XCTAssertNil(fake.object(t.ciphertextKey))

        // A file nested inside a trashed folder is inside the trash too.
        let trashedFolder = try await node(session, "Folder", in: trashId)
        let inner = try await node(session, "inner.txt", in: try XCTUnwrap(trashedFolder.dirId))
        let inTrashInner = try await session.isInVaultTrash(inner)
        XCTAssertTrue(inTrashInner)
        let v12 = try await session.trashOrDelete(inner)
        XCTAssertEqual(v12, .deletedPermanently)
        let v13 = try await names(session, try XCTUnwrap(trashedFolder.dirId))
        XCTAssertEqual(v13, [])

        // The trash folder itself.
        let trashNode = try await node(session, "CryptoMako Trash")
        let inTrashSelf = try await session.isInVaultTrash(trashNode)
        XCTAssertTrue(inTrashSelf)
        let v14 = try await session.trashOrDelete(trashNode)
        XCTAssertEqual(v14, .deletedPermanently)
        let v15 = try await names(session)
        XCTAssertEqual(v15, [])
        let gone = try await session.vaultTrashId()
        XCTAssertNil(gone)
    }

    func testReusesExistingTrashFolderAndEmptyTrash() async throws {
        let store = makeStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        // As if CryptoMako on Mac had created the trash and put something in it.
        let macTrash = try await session.createDirectory(parentDirId: "", cleartextName: "CryptoMako Trash")
        let macTrashId = try XCTUnwrap(macTrash.dirId)
        _ = try await session.createOrOverwriteFile(parentDirId: macTrashId, cleartextName: "from-mac.txt", contentsURL: try file("m"))

        let f = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "phone.txt", contentsURL: try file("p"))
        try await session.trashOrDelete(f)
        let v16 = try await session.vaultTrashId()
        XCTAssertEqual(v16, macTrashId, "existing folder reused, no second trash")
        let v17 = try await names(session)
        XCTAssertEqual(v17, ["CryptoMako Trash"])
        let v18 = try await names(session, macTrashId)
        XCTAssertEqual(v18, ["from-mac.txt", "phone.txt"])

        // Nothing empties the trash on its own; Empty Trash removes its contents, keeps the folder.
        let v19 = try await session.emptyVaultTrash()
        XCTAssertEqual(v19, 2)
        let v20 = try await names(session, macTrashId)
        XCTAssertEqual(v20, [])
        let v21 = try await session.vaultTrashId()
        XCTAssertEqual(v21, macTrashId)
        let v22 = try await session.emptyVaultTrash()
        XCTAssertEqual(v22, 0)
    }
}
