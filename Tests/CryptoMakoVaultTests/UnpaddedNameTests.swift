import CryptoMakoS3
import CryptomatorCryptoLib
@testable import CryptoMakoVault
import Foundation
import XCTest

/// CryptoMako for Windows wrote base64url names without '=' padding. iOS must read them,
/// keep writing padded names, collapse padded/unpadded twins in listings, and act on the
/// key each entry was actually stored under.
final class UnpaddedNameTests: XCTestCase {
    private let windowsExample = "3J-eFA2amSk9v6sUF8kqxP4w1T4v9LY"

    // MARK: Helpers

    private func makeVault() async throws -> (InMemoryStore, VaultSession) {
        let store = InMemoryStore(objects: [:])
        let session = try await VaultCreator.create(store: store, location: .local(), passphrase: "longenough")
        return (store, session)
    }

    private func tempFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unpadded-\(UUID().uuidString)")
        try Data(text.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func read(_ session: VaultSession, _ node: VaultNode) async throws -> String {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("unpadded-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        try await session.fetch(node: node, to: out)
        return String(decoding: try Data(contentsOf: out), as: UTF8.self)
    }

    /// Renames every stored key segment "<stem>=.c9r" / "<stem>==.c9r" to its unpadded form
    /// (what Windows wrote). Returns (old, new) key pairs.
    @discardableResult
    private func stripPadding(_ store: InMemoryStore, matching segment: String) -> [(String, String)] {
        var moved: [(String, String)] = []
        var objects = store.objects
        for (key, data) in objects where key.contains(segment) {
            let unpaddedSegment = CipherNames.unpaddedStem(segment) + ".c9r"
            let newKey = key.replacingOccurrences(of: segment, with: unpaddedSegment)
            objects[key] = nil
            objects[newKey] = data
            moved.append((key, newKey))
        }
        store.objects = objects
        return moved
    }

    // MARK: Padding helper

    func testPaddingHelper() {
        XCTAssertEqual(CipherNames.padded(windowsExample), windowsExample + "=")
        XCTAssertEqual(CipherNames.padded("abcdef"), "abcdef==")
        XCTAssertEqual(CipherNames.padded("abcd"), "abcd")
        XCTAssertEqual(CipherNames.padded("abcdef=="), "abcdef==", "already padded stays")
        XCTAssertEqual(CipherNames.padded("abcd=="), "abcd", "over-padding is normalised")
        XCTAssertEqual(CipherNames.padded("abcde"), "abcde", "impossible length is left alone")
        XCTAssertEqual(CipherNames.unpaddedStem("abc=.c9r"), "abc")
        XCTAssertTrue(CipherNames.isCanonical("abcd.c9r"))
        XCTAssertTrue(CipherNames.isCanonical("abcdef==.c9r"))
        XCTAssertFalse(CipherNames.isCanonical(windowsExample + ".c9r"))
        XCTAssertTrue(CipherNames.isCanonical("HASH.c9s"))
    }

    func testWindowsExampleDecodesOnlyOnceRepadded() {
        XCTAssertNil(Data(base64UrlEncoded: windowsExample), "Foundation rejects unpadded base64")
        let bytes = Data(base64UrlEncoded: CipherNames.padded(windowsExample))
        XCTAssertEqual(bytes?.count, 23, "16-byte SIV tag + 7-byte name")
    }

    func testWindowsExampleFromAnotherVaultIsSkippedNotFatal() async throws {
        let (store, session) = try await makeVault()
        let root = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: session.cryptor, dirId: "")
        store.objects[root + windowsExample + ".c9r"] = Data("not ours".utf8)
        let nodes = try await session.list(dirId: "")
        XCTAssertTrue(nodes.isEmpty, "a name this key can't decrypt is skipped")
    }

    // MARK: Files

    func testUnpaddedFileListsOpensOverwritesInPlaceAndDeletes() async throws {
        let (store, session) = try await makeVault()
        let written = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "hello.txt", contentsURL: try tempFile("one"))
        XCTAssertTrue(written.cipherName.hasSuffix("==.c9r"), "iOS keeps writing padded names: \(written.cipherName)")
        let moved = stripPadding(store, matching: written.cipherName)
        XCTAssertEqual(moved.count, 1)
        let unpaddedKey = moved[0].1

        let nodes = try await session.list(dirId: "")
        XCTAssertEqual(nodes.map(\.cleartextName), ["hello.txt"])
        let node = try XCTUnwrap(nodes.first)
        XCTAssertEqual(node.ciphertextKey, unpaddedKey, "operations use the stored key")
        XCTAssertFalse(CipherNames.isCanonical(node.cipherName))
        let opened = try await read(session, node)
        XCTAssertEqual(opened, "one")
        let names = try await session.listFileNames(dirId: "")
        XCTAssertEqual(names, ["hello.txt"])
        let resolvedFile = try await session.resolveFile(cleartextPath: "/hello.txt")
        XCTAssertEqual(resolvedFile.ciphertextKey, unpaddedKey)

        // Overwrite (If-Match) goes to the unpadded key; no padded twin appears.
        let updated = try await session.createOrOverwriteFile(
            parentDirId: "", cleartextName: "hello.txt", contentsURL: try tempFile("two"),
            condition: .ifMatch(try XCTUnwrap(node.eTag)), replacing: node
        )
        XCTAssertEqual(updated.ciphertextKey, unpaddedKey)
        XCTAssertNil(store.objects[written.ciphertextKey], "no padded twin")
        let reread = try await session.list(dirId: "")
        XCTAssertEqual(reread.count, 1)
        let rereadText = try await read(session, reread[0])
        XCTAssertEqual(rereadText, "two")

        try await session.deleteFile(node: reread[0])
        XCTAssertNil(store.objects[unpaddedKey])
        let afterDelete = try await session.list(dirId: "")
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testRenameAndMoveOfUnpaddedFileRemoveTheStoredKey() async throws {
        let (store, session) = try await makeVault()
        let folder = try await session.createDirectory(parentDirId: "", cleartextName: "Inbox")
        let written = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "hello.txt", contentsURL: try tempFile("body"))
        let unpaddedKey = stripPadding(store, matching: written.cipherName)[0].1
        let node = try await session.list(dirId: "").first { $0.cleartextName == "hello.txt" }!

        let renamed = try await session.moveNode(node, toParentDirId: "", newName: "renamed.txt")
        XCTAssertNil(store.objects[unpaddedKey], "the unpadded original is removed, not left as a duplicate")
        XCTAssertNil(store.objects[written.ciphertextKey])
        XCTAssertTrue(CipherNames.isCanonical(renamed.cipherName))

        let moved = try await session.moveNode(renamed, toParentDirId: folder.dirId!, newName: "renamed.txt")
        let rootNames = try await session.list(dirId: "").map(\.cleartextName)
        XCTAssertEqual(rootNames, ["Inbox"])
        let inside = try await session.list(dirId: folder.dirId!)
        XCTAssertEqual(inside.map(\.cleartextName), ["renamed.txt"])
        XCTAssertEqual(inside[0].ciphertextKey, moved.ciphertextKey)
        let text = try await read(session, inside[0])
        XCTAssertEqual(text, "body")
    }

    // MARK: Folders

    func testUnpaddedFolderResolvesAndIsReusedNotDuplicated() async throws {
        let (store, session) = try await makeVault()
        let docs = try await session.createDirectory(parentDirId: "", cleartextName: "Docs")
        XCTAssertTrue(docs.cipherName.hasSuffix("=.c9r"), docs.cipherName)
        _ = try await session.createOrOverwriteFile(parentDirId: docs.dirId!, cleartextName: "a.txt", contentsURL: try tempFile("a"))
        stripPadding(store, matching: docs.cipherName)

        let listed = try await session.list(dirId: "")
        XCTAssertEqual(listed.map(\.cleartextName), ["Docs"])
        XCTAssertEqual(listed[0].dirId, docs.dirId)
        XCTAssertFalse(CipherNames.isCanonical(listed[0].cipherName))
        let resolved = try await session.resolve(cleartextPath: "/Docs/a.txt")
        let text = try await read(session, resolved)
        XCTAssertEqual(text, "a")

        let existing = try await session.existingDirectoryId(parentDirId: "", cleartextName: "Docs")
        XCTAssertEqual(existing, docs.dirId)
        let ensured = try await session.ensureDirectoryPath("Docs")
        XCTAssertEqual(ensured, docs.dirId)
        let markers = store.objects.keys.filter { $0.hasSuffix("/dir.c9r") }
        XCTAssertEqual(markers.count, 1, "no padded twin folder was created: \(markers)")

        // Renaming the folder moves only its marker; contents stay reachable.
        let renamed = try await session.moveNode(listed[0], toParentDirId: "", newName: "Papers")
        XCTAssertEqual(renamed.dirId, docs.dirId)
        let afterRename = try await session.list(dirId: "")
        XCTAssertEqual(afterRename.map(\.cleartextName), ["Papers"])
        let child = try await session.resolve(cleartextPath: "/Papers/a.txt")
        XCTAssertEqual(child.cleartextName, "a.txt")
    }

    // MARK: Duplicate pair

    func testPaddedAndUnpaddedTwinShowOnceAndOperationsUseTheirOwnKey() async throws {
        let (store, session) = try await makeVault()
        let padded = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "report.txt", contentsURL: try tempFile("from iOS"))
        // The Windows copy of the same name, unpadded, with other contents.
        let windowsOnly = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "scratch.txt", contentsURL: try tempFile("from Windows"))
        let unpaddedKey = padded.ciphertextKey.replacingOccurrences(of: padded.cipherName, with: CipherNames.unpaddedStem(padded.cipherName) + ".c9r")
        store.objects[unpaddedKey] = store.objects[windowsOnly.ciphertextKey]
        // Re-encrypt "from Windows" under report.txt's header isn't needed: contents are
        // independent of the name in format 8, so the copied ciphertext decrypts fine.
        store.objects[windowsOnly.ciphertextKey] = nil

        let listing = try await session.list(dirId: "")
        XCTAssertEqual(listing.map(\.cleartextName), ["report.txt"], "one entry for the twin pair")
        XCTAssertEqual(listing[0].ciphertextKey, padded.ciphertextKey, "padded (CryptoMako-written) copy is shown")
        let fileNodes = try await session.listFileNodes(dirId: "")
        XCTAssertEqual(fileNodes.count, 1)
        let index = DirectoryIndex(session: session)
        let byId = try await index.file(parentDirId: "", cipherName: listing[0].cipherName)
        XCTAssertEqual(byId?.ciphertextKey, padded.ciphertextKey)

        // Overwrite the shown one: only its key changes.
        let before = store.objects[unpaddedKey]
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "report.txt", contentsURL: try tempFile("edited"), replacing: listing[0])
        XCTAssertEqual(store.objects[unpaddedKey], before, "the twin is untouched")

        // Deleting the shown one removes exactly its key; the twin then appears with its own key.
        try await session.deleteFile(node: listing[0])
        XCTAssertNil(store.objects[padded.ciphertextKey])
        let after = try await session.list(dirId: "")
        XCTAssertEqual(after.map(\.cleartextName), ["report.txt"])
        XCTAssertEqual(after[0].ciphertextKey, unpaddedKey)
        let text = try await read(session, after[0])
        XCTAssertEqual(text, "from Windows")
    }

    func testCollapsingKeepsFirstOrderAndSeparatesKinds() {
        func node(_ name: String, _ cipher: String, _ kind: NodeKind) -> VaultNode {
            VaultNode(cleartextName: name, kind: kind, cipherName: cipher, parentDirId: "", dirId: kind == .directory ? "id" : nil, ciphertextKey: cipher, size: nil, eTag: nil)
        }
        let result = CipherNames.collapsingDuplicates([
            node("a", "AAAAAA.c9r", .file),        // unpadded
            node("b", "BBBB.c9r", .file),
            node("a", "AAAAAA==.c9r", .file),      // padded twin wins
            node("a", "CCCCCC.c9r", .directory),   // folder with the same name is separate
            node("b", "DDDDDD.c9r", .file),        // second unpadded twin of a canonical: ignored
        ])
        XCTAssertEqual(result.map(\.ciphertextKey), ["AAAAAA==.c9r", "BBBB.c9r", "CCCCCC.c9r"])
    }

    // MARK: Shortened names

    func testShortenedNameDecodesFromStoredUnpaddedNameC9s() async throws {
        let (store, session) = try await makeVault()
        let longName = String(repeating: "a", count: 167) + ".txt" // 171 chars: base64 ends with "=="
        let written = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: longName, contentsURL: try tempFile("long"))
        XCTAssertTrue(written.cipherName.hasSuffix(".c9s"), written.cipherName)
        let folder = String(written.ciphertextKey.dropLast("contents.c9r".count))
        let stored = String(decoding: try XCTUnwrap(store.objects[folder + "name.c9s"]), as: UTF8.self)
        XCTAssertTrue(stored.hasSuffix("==.c9r"), stored)
        // Windows-style: name.c9s holds the unpadded long name (hash folder unchanged).
        store.objects[folder + "name.c9s"] = Data((CipherNames.unpaddedStem(stored) + ".c9r").utf8)

        let nodes = try await session.list(dirId: "")
        XCTAssertEqual(nodes.map(\.cleartextName), [longName])
        XCTAssertEqual(nodes[0].ciphertextKey, written.ciphertextKey)
        let fileNodes = try await session.listFileNodes(dirId: "")
        XCTAssertEqual(fileNodes.map(\.cleartextName), [longName])

        // Overwriting in place keeps the stored name.c9s as it is.
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: longName, contentsURL: try tempFile("long 2"), replacing: nodes[0])
        let nameAfter = String(decoding: try XCTUnwrap(store.objects[folder + "name.c9s"]), as: UTF8.self)
        XCTAssertFalse(nameAfter.contains("="), "name.c9s is authoritative and left alone")
        let text = try await read(session, nodes[0])
        XCTAssertEqual(text, "long 2")
    }
}
