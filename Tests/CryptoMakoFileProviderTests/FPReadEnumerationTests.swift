import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import XCTest

@testable import CryptoMakoFileProviderKit

/// item(for:), fetchContents and enumeration through the real extension over an
/// in-memory bucket.
final class FPReadEnumerationTests: XCTestCase {
    private var h: FPHarness!

    override func setUp() async throws {
        h = try await FPHarness.make()
    }

    override func tearDown() async throws {
        XCTAssertEqual(h?.extraCompletions.value ?? 0, 0, "a completion handler ran more than once")
        h?.cleanUp()
    }

    func testSystemContainersAndRoot() async throws {
        let root = try await h.item(.rootContainer)
        XCTAssertEqual(root.filename, "CryptoMako - Photos")
        XCTAssertEqual(root.itemIdentifier, .rootContainer)
        let trash = try await h.item(.trashContainer)
        XCTAssertEqual(trash.itemIdentifier, .trashContainer)
        let ws = try await h.item(.workingSet)
        XCTAssertEqual(ws.itemIdentifier, .workingSet)
        XCTAssertEqual(h.unlockCount.value, 0, "system containers never need an unlock")
    }

    func testUnknownItemsFailWithNoSuchItem() async throws {
        await expectFPError(.noSuchItem) { try await self.h.item(NSFileProviderItemIdentifier("garbage")) }
        await expectFPError(.noSuchItem) { try await self.h.item(ItemID.file(parentDirId: "", cipherName: "missing.c9r")) }
        await expectFPError(.noSuchItem) { try await self.h.item(ItemID.directory(dirId: "no-such-dir", parentDirId: "")) }
        await expectFPError(.noSuchItem) { try await self.h.fetch(ItemID.directory(dirId: "x", parentDirId: "")) }
        await expectFPError(.noSuchItem) { try await self.h.fetch(ItemID.file(parentDirId: "", cipherName: "missing.c9r")) }
        XCTAssertThrowsError(try h.enumerator(ItemID.file(parentDirId: "", cipherName: "x.c9r"))) { XCTAssertFPError($0, .noSuchItem) }
        XCTAssertThrowsError(try h.enumerator(NSFileProviderItemIdentifier("garbage"))) { XCTAssertFPError($0, .noSuchItem) }
    }

    func testEmptyFolderEnumeratesNothingInOnePage() async throws {
        let root = try await h.list()
        XCTAssertTrue(root.items.isEmpty)
        XCTAssertNil(root.next)
        let folder = try await h.createFolder("Empty")
        let inside = try await h.list(folder.itemIdentifier)
        XCTAssertTrue(inside.items.isEmpty)
        XCTAssertNil(inside.next)
    }

    func testNestedFoldersKeepExactParentChain() async throws {
        // a/b/c/d/e with a file at the bottom, made by "another device".
        var dirIds = [""]
        for name in ["a", "b", "c", "d", "e"] {
            let node = try await h.mkdir(name, in: dirIds.last!)
            dirIds.append(node.dirId!)
        }
        try await h.putFile("deep.txt", "bottom", in: dirIds.last!)

        // Walk down like Files does, always passing the container's own identifier.
        var container: NSFileProviderItemIdentifier = .rootContainer
        for (depth, name) in ["a", "b", "c", "d", "e"].enumerated() {
            let items = try await h.list(container).items
            XCTAssertEqual(items.map(\.filename), [name])
            XCTAssertEqual(items[0].parentItemIdentifier, container, "depth \(depth)")
            XCTAssertEqual(items[0].itemIdentifier, ItemID.directory(dirId: dirIds[depth + 1], parentDirId: dirIds[depth]))
            container = items[0].itemIdentifier
        }
        let deep = try await h.child("deep.txt", of: container)
        XCTAssertEqual(deep.parentItemIdentifier, container)

        // A fresh extension process (cold DirectoryIndex) resolves the same ids by walking.
        h.rebuild()
        let e = try await h.item(container)
        XCTAssertEqual(e.filename, "e")
        XCTAssertEqual(e.parentItemIdentifier, ItemID.directory(dirId: dirIds[4], parentDirId: dirIds[3]))
        h.rebuild()
        let deepAgain = try await h.item(deep.itemIdentifier)
        XCTAssertEqual(deepAgain.filename, "deep.txt")
        XCTAssertEqual(deepAgain.parentItemIdentifier, container)
        let (data, _) = try await h.fetch(deep.itemIdentifier)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "bottom")
        // A top-level-style id (d:/<dirId>) for a nested folder still resolves (no hint).
        h.rebuild()
        let viaShort = try await h.item(ItemID.directoryIdentifier(dirId: dirIds[3]))
        XCTAssertEqual(viaShort.filename, "c")
        XCTAssertEqual(viaShort.parentItemIdentifier, ItemID.directory(dirId: dirIds[2], parentDirId: dirIds[1]))
    }

    func testLargeFolderComesBackCompleteSortedAndUnique() async throws {
        let folder = try await h.mkdir("Big")
        let count = 300
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<count {
                group.addTask { try await self.h.putFile(String(format: "file %04d.txt", i), "\(i)", in: folder.dirId!) }
            }
            try await group.waitForAll()
        }
        let container = ItemID.directory(dirId: folder.dirId!, parentDirId: "")
        let page = try await h.list(container)
        XCTAssertNil(page.next, "one page: S3 listing is paged inside the store, not by Files")
        XCTAssertEqual(page.items.count, count)
        XCTAssertEqual(Set(page.items.map(\.itemIdentifier)).count, count, "identifiers are unique")
        XCTAssertEqual(page.items.map(\.filename), (0..<count).map { String(format: "file %04d.txt", $0) })
    }

    func testPaddedUnicodeAndLongNamesRoundTrip() async throws {
        // Names of every length 1…24 hit every base64 padding case; plus unicode and a
        // name long enough to be shortened to .c9s.
        var names = (1...24).map { String(repeating: "x", count: $0) }
        names += ["café résumé.txt", "日本語のファイル.md", "emoji 🙂.txt", String(repeating: "n", count: 200) + ".txt"]
        for name in names { try await h.putFile(name, "body of " + name) }
        let items = try await h.list().items
        XCTAssertEqual(Set(items.map(\.filename)), Set(names))
        let long = try XCTUnwrap(items.first { $0.filename.count > 200 })
        guard case .file(_, let cipher)? = parsed(long.itemIdentifier) else { return XCTFail("file id") }
        XCTAssertTrue(cipher.hasSuffix(".c9s"), "long names are shortened: \(cipher)")
        XCTAssertTrue(h.fpStore.keys.contains { $0.hasSuffix(cipher + "/name.c9s") })
        XCTAssertTrue(h.fpStore.keys.contains { $0.hasSuffix(cipher + "/contents.c9r") })
        for item in items {
            let (data, fetched) = try await h.fetch(item.itemIdentifier)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "body of " + item.filename)
            XCTAssertEqual(fetched.documentSize??.intValue, data.count, "item after download reports the cleartext size")
            XCTAssertEqual(item.documentSize??.intValue, data.count)
        }
        // Every regular (non-shortened) name on the bucket is padded base64url.
        for key in h.fpStore.keys where key.hasSuffix(".c9r") && !key.hasSuffix("/dir.c9r") && !key.hasSuffix("/dirid.c9r") && !key.hasSuffix("/contents.c9r") {
            let bare = String(key.split(separator: "/").last!.dropLast(4))
            XCTAssertEqual(bare.count % 4, 0, "padded name: \(bare)")
        }
    }

    func testFetchZeroByteFile() async throws {
        let item = try await h.create(TemplateItem(parent: .rootContainer, name: "empty.txt", type: .plainText), contents: nil)
        let (data, fetched) = try await h.fetch(item.itemIdentifier)
        XCTAssertTrue(data.isEmpty)
        XCTAssertEqual(fetched.documentSize??.intValue, 0)
    }

    func testFetchFailsClosedOnS3Error() async throws {
        let item = try await h.createFile("a.txt", "hello")
        h.fpStore.failWhen = { op, key in op == "get" && key.hasSuffix(".c9r") && !key.hasSuffix("dir.c9r") ? ObjectStoreError.unavailable("503") : nil }
        do {
            _ = try await h.fetch(item.itemIdentifier)
            XCTFail("expected failure")
        } catch {
            XCTAssertTrue("\(error)".contains("503") || (error as? ObjectStoreError) != nil, "\(error)")
        }
    }

    func testWorkingSetAndTrashEnumerators() async throws {
        let docs = try await h.createFolder("Docs")
        _ = try await h.createFile("a.txt", "a", in: docs.itemIdentifier)
        _ = try await h.list(docs.itemIdentifier) // Files has now seen Docs.
        let ws = try await h.list(.workingSet).items
        XCTAssertEqual(Set(ws.map(\.filename)), ["Docs", "a.txt"])
        let a = try XCTUnwrap(ws.first { $0.filename == "a.txt" })
        XCTAssertEqual(a.parentItemIdentifier, docs.itemIdentifier, "working-set items carry their exact parent")
        let trash = try await h.list(.trashContainer)
        XCTAssertTrue(trash.items.isEmpty)
    }
}

