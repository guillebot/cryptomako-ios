import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import UniformTypeIdentifiers
import XCTest

@testable import CryptoMakoFileProviderKit

/// Identifier and item mapping: what Files sees for the root, system containers,
/// folders and files (no vault needed).
final class FPItemMappingTests: XCTestCase {
    private func node(_ name: String, parent: String = "", cipher: String = "abc=.c9r", size: Int64? = 100, eTag: String? = "v7") -> VaultNode {
        VaultNode(cleartextName: name, kind: .file, cipherName: cipher, parentDirId: parent, dirId: nil,
                  ciphertextKey: "vault/d/AA/BBB/" + cipher, size: size, eTag: eTag)
    }

    func testRootAndDirectoryIdentifiers() {
        XCTAssertEqual(ItemID.directory(dirId: "", parentDirId: "x"), .rootContainer)
        XCTAssertEqual(ItemID.directoryIdentifier(dirId: ""), .rootContainer)
        XCTAssertEqual(ItemID.directoryRef(""), .rootContainer)
        let top = ItemID.directory(dirId: "D1", parentDirId: "")
        XCTAssertEqual(top, ItemID.directoryIdentifier(dirId: "D1"), "top-level folder: d:/<dirId> both ways")
        XCTAssertEqual(top, ItemID.directoryRef("D1"))
        let nested = ItemID.directory(dirId: "D2", parentDirId: "D1")
        XCTAssertNotEqual(nested, ItemID.directoryIdentifier(dirId: "D2"), "nested ids carry their real parent")
        XCTAssertEqual(ItemID.parse(nested), .directory(dirId: "D2", parentDirId: "D1"))
        XCTAssertEqual(ItemID.parse(.rootContainer), .root)
    }

    func testFileIdentifierRoundTripsAndForeignIdsFailClosed() {
        let id = ItemID.file(parentDirId: "D1", cipherName: "Zm9v.c9r")
        XCTAssertEqual(ItemID.parse(id), .file(parentDirId: "D1", cipherName: "Zm9v.c9r"))
        XCTAssertEqual(ItemID.node(node("a.txt", parent: "D1", cipher: "Zm9v.c9r")), id)
        XCTAssertNil(ItemID.parse(NSFileProviderItemIdentifier("not-a-vault-id")))
        XCTAssertNil(ItemID.parse(.trashContainer))
        XCTAssertNil(ItemID.parse(.workingSet))
    }

    func testRootItemIsNamedAfterTheFilesLocationAndCannotBeDeleted() {
        let root = VaultItem.root(displayName: "CryptoMako - Photos")
        XCTAssertEqual(root.itemIdentifier, .rootContainer)
        XCTAssertEqual(root.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(root.filename, "CryptoMako - Photos")
        XCTAssertEqual(root.contentType, .folder)
        XCTAssertTrue(root.capabilities.contains(.allowsAddingSubItems))
        XCTAssertTrue(root.capabilities.contains(.allowsContentEnumerating))
        XCTAssertFalse(root.capabilities.contains(.allowsDeleting))
        XCTAssertFalse(root.capabilities.contains(.allowsRenaming))
        XCTAssertFalse(root.capabilities.contains(.allowsReparenting))
        XCTAssertNil(root.documentSize)
    }

    func testTrashAndWorkingSetItems() {
        let trash = VaultItem.trashContainerItem()
        XCTAssertEqual(trash.itemIdentifier, .trashContainer)
        XCTAssertEqual(trash.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(trash.contentType, .folder)
        XCTAssertFalse(trash.capabilities.contains(.allowsDeleting))
        let ws = VaultItem.workingSetItem()
        XCTAssertEqual(ws.itemIdentifier, .workingSet)
        XCTAssertTrue(ws.capabilities.contains(.allowsContentEnumerating))
        XCTAssertFalse(ws.capabilities.contains(.allowsWriting))
        XCTAssertTrue(ws.isDownloaded)
        XCTAssertTrue(ws.isUploaded)
    }

    func testDirectoryItem() {
        let top = VaultItem.directory(dirId: "D1", parentDirId: "", name: "Taxes")
        XCTAssertEqual(top.itemIdentifier, ItemID.directory(dirId: "D1", parentDirId: ""))
        XCTAssertEqual(top.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(top.filename, "Taxes")
        XCTAssertEqual(top.contentType, .folder)
        for cap: NSFileProviderItemCapabilities in [.allowsDeleting, .allowsRenaming, .allowsReparenting, .allowsAddingSubItems, .allowsContentEnumerating] {
            XCTAssertTrue(top.capabilities.contains(cap), "\(cap)")
        }
        XCTAssertFalse(top.capabilities.contains(.allowsTrashing), "Delete goes through deleteItem, never the local .Trash")
        XCTAssertEqual(String(decoding: top.itemVersion.contentVersion, as: UTF8.self), "dir-v2")
        XCTAssertNil(FileProviderExtension.eTag(from: top.itemVersion), "folder versions are never ETags")

        let nested = VaultItem.directory(dirId: "D2", parentDirId: "D1", name: "2026")
        XCTAssertEqual(nested.parentItemIdentifier, ItemID.directoryIdentifier(dirId: "D1"))
        let exact = VaultItem.directory(dirId: "D2", parentDirId: "D1", name: "2026", parentItemIdentifier: ItemID.directory(dirId: "D1", parentDirId: "D0"))
        XCTAssertEqual(exact.parentItemIdentifier.rawValue, ItemID.directory(dirId: "D1", parentDirId: "D0").rawValue)
    }

    func testFileItemMapping() {
        let file = VaultItem.file(node: node("Report.PDF", parent: "D1", size: 68 + 1000 + 28, eTag: "\"etag-1\""))
        XCTAssertEqual(file.itemIdentifier, ItemID.file(parentDirId: "D1", cipherName: "abc=.c9r"))
        XCTAssertEqual(file.parentItemIdentifier, ItemID.directoryIdentifier(dirId: "D1"))
        XCTAssertEqual(file.filename, "Report.PDF")
        XCTAssertEqual(file.contentType, .pdf)
        XCTAssertEqual(file.documentSize?.int64Value, 1000, "Files shows the cleartext size, not the ciphertext size")
        XCTAssertEqual(String(decoding: file.itemVersion.contentVersion, as: UTF8.self), "\"etag-1\"")
        XCTAssertEqual(file.itemVersion.contentVersion, file.itemVersion.metadataVersion)
        XCTAssertEqual(FileProviderExtension.eTag(from: file.itemVersion), "\"etag-1\"")
        XCTAssertFalse(file.isDownloaded)
        XCTAssertTrue(file.isUploaded)
        XCTAssertEqual(file.capabilities, [.allowsReading, .allowsWriting, .allowsDeleting, .allowsRenaming, .allowsReparenting])
    }

    func testFileContentTypesAndUnknownVersions() {
        XCTAssertEqual(VaultItem.file(node: node("a.txt")).contentType, .plainText)
        XCTAssertEqual(VaultItem.file(node: node("photo.jpeg")).contentType, .jpeg)
        XCTAssertEqual(VaultItem.file(node: node("tiny.png")).contentType, .png)
        XCTAssertEqual(VaultItem.file(node: node("Makefile")).contentType, .data)
        XCTAssertEqual(VaultItem.file(node: node("weird.zzzqqq")).contentType.conforms(to: .data), true)
        XCTAssertEqual(VaultItem.file(node: node(".hidden")).contentType, .data)
        let unknown = VaultItem.file(node: node("x.bin", size: nil, eTag: nil))
        XCTAssertNil(unknown.documentSize)
        XCTAssertEqual(String(decoding: unknown.itemVersion.contentVersion, as: UTF8.self), "0")
        XCTAssertNil(FileProviderExtension.eTag(from: unknown.itemVersion), "no ETag means an unconditional base")
        XCTAssertNil(FileProviderExtension.eTag(from: NSFileProviderItemVersion()))
        XCTAssertEqual(VaultItem.file(node: node("empty", size: 68)).documentSize?.int64Value, 0)
    }

    func testWithIdentifierKeepsEverythingElse() {
        let file = VaultItem.file(node: node("a.txt", parent: "D1"), parentItemIdentifier: ItemID.directory(dirId: "D1", parentDirId: "D0"))
        let other = NSFileProviderItemIdentifier("old-id")
        let copy = file.withIdentifier(other)
        XCTAssertEqual(copy.itemIdentifier, other)
        XCTAssertEqual(copy.parentItemIdentifier, file.parentItemIdentifier)
        XCTAssertEqual(copy.filename, file.filename)
        XCTAssertEqual(copy.contentType, file.contentType)
        XCTAssertEqual(copy.capabilities, file.capabilities)
        XCTAssertEqual(copy.documentSize, file.documentSize)
        XCTAssertEqual(copy.itemVersion.contentVersion, file.itemVersion.contentVersion)
        XCTAssertEqual(copy.isDownloaded, file.isDownloaded)
    }

    func testListingItemsSkipSymlinksAndFoldersWithoutDirId() {
        let container = ItemID.directory(dirId: "D1", parentDirId: "")
        let nodes = [
            node("a.txt", parent: "D1"),
            VaultNode(cleartextName: "sub", kind: .directory, cipherName: "s.c9r", parentDirId: "D1", dirId: "D2", ciphertextKey: "k", size: nil, eTag: nil),
            VaultNode(cleartextName: "broken", kind: .directory, cipherName: "b.c9r", parentDirId: "D1", dirId: nil, ciphertextKey: "k2", size: nil, eTag: nil),
            VaultNode(cleartextName: "link", kind: .symlink, cipherName: "l.c9r", parentDirId: "D1", dirId: nil, ciphertextKey: "k3", size: nil, eTag: nil),
        ]
        let items = VaultListingItems.items(nodes: nodes, dirId: "D1", containerIdentifier: container)
        XCTAssertEqual(items.map(\.filename), ["a.txt", "sub"])
        XCTAssertTrue(items.allSatisfy { $0.parentItemIdentifier == container }, "children point at the exact container id")
        XCTAssertEqual(items[1].itemIdentifier, ItemID.directory(dirId: "D2", parentDirId: "D1"))
    }

    func testConflictDeviceNameIsSanitized() {
        FileProviderExtension.deviceNameOverride = "Guille's iPhone: 15/Pro"
        defer { FileProviderExtension.deviceNameOverride = nil }
        XCTAssertEqual(FileProviderExtension.deviceName(), "Guille's iPhone 15Pro")
        FileProviderExtension.deviceNameOverride = " / "
        XCTAssertEqual(FileProviderExtension.deviceName(), "another device")
        FileProviderExtension.deviceNameOverride = nil
        XCTAssertFalse(FileProviderExtension.deviceName().isEmpty)
    }

    func testEmptyEnumeratorForTrash() async {
        let e = EmptyVaultEnumerator()
        let items: [NSFileProviderItem] = await withCheckedContinuation { c in
            e.enumerateItems(for: EnumObserver { c.resume(returning: (try? $0.get().0) ?? []) },
                             startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        }
        XCTAssertTrue(items.isEmpty)
        let start = NSFileProviderSyncAnchor(Data("a1".utf8))
        let batch: ChangeBatch? = await withCheckedContinuation { c in
            e.enumerateChanges(for: ChangeObserver { c.resume(returning: try? $0.get()) }, from: start)
        }
        XCTAssertEqual(batch?.anchor, start)
        XCTAssertEqual(batch?.moreComing, false)
        let anchor: NSFileProviderSyncAnchor? = await withCheckedContinuation { c in e.currentSyncAnchor { c.resume(returning: $0) } }
        XCTAssertEqual(anchor, NSFileProviderSyncAnchor(Data("empty".utf8)))
        e.invalidate()
    }
}

