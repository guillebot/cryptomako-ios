import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import XCTest

@testable import CryptoMakoFileProviderKit

/// createItem / modifyItem / deleteItem through the extension. Every success must be a
/// remote commit; every failure must leave the bucket as it was (fail closed).
final class FPOperationTests: XCTestCase {
    private var h: FPHarness!

    override func setUp() async throws {
        h = try await FPHarness.make()
    }

    override func tearDown() async throws {
        XCTAssertEqual(h?.extraCompletions.value ?? 0, 0, "a completion handler ran more than once")
        h?.cleanUp()
    }

    private func text(_ id: NSFileProviderItemIdentifier) async throws -> String {
        String(decoding: try await h.fetch(id).data, as: UTF8.self)
    }

    private func rootNames() async throws -> [String] {
        try await h.session.list(dirId: "").map(\.cleartextName).sorted()
    }

    private var trashID: String {
        get async throws {
            guard let id = try await h.session.vaultTrashId() else { throw FPTestError.noResult }
            return id
        }
    }

    // MARK: Create

    func testCreateFileAndFolderCommitRemotely() async throws {
        let file = try await h.createFile("notes.txt", "hello")
        XCTAssertEqual(file.filename, "notes.txt")
        XCTAssertEqual(file.parentItemIdentifier, .rootContainer)
        guard case .file(let parent, let cipher)? = parsed(file.itemIdentifier) else { return XCTFail("file id") }
        XCTAssertEqual(parent, "")
        XCTAssertTrue(h.fpStore.keys.contains { $0.hasSuffix("/" + cipher) }, "ciphertext object exists")
        XCTAssertFalse(h.fpStore.keys.contains { $0.contains("notes") }, "bucket never sees the cleartext name")
        let text = try await text(file.itemIdentifier)
        XCTAssertEqual(text, "hello")

        let folder = try await h.createFolder("Projects")
        XCTAssertEqual(folder.contentType, .folder)
        guard case .directory(let dirId, let p)? = parsed(folder.itemIdentifier) else { return XCTFail("dir id") }
        XCTAssertEqual(p, "")
        let sub = try await h.createFolder("2027", in: folder.itemIdentifier)
        XCTAssertEqual(sub.parentItemIdentifier, folder.itemIdentifier)
        XCTAssertEqual(parsed(sub.itemIdentifier).flatMap { if case .directory(_, let pp) = $0 { return pp } else { return nil } }, dirId)
        let inner = try await h.createFile("plan.md", "# plan", in: sub.itemIdentifier)
        XCTAssertEqual(inner.parentItemIdentifier, sub.itemIdentifier)
        let names = try await h.names(sub.itemIdentifier)
        XCTAssertEqual(names, ["plan.md"])
        let rootNames = try await rootNames()
        XCTAssertEqual(rootNames, ["Projects", "notes.txt"])
    }

    func testCreateWithoutContentsMakesAnEmptyFile() async throws {
        let item = try await h.create(TemplateItem(parent: .rootContainer, name: "blank.txt", type: .plainText))
        let data = try await h.fetch(item.itemIdentifier).data
        XCTAssertTrue(data.isEmpty)
    }

    func testCreateUnderAnUnknownParentFails() async throws {
        h.fpStore.resetCounts()
        await expectFPError(.noSuchItem) {
            try await self.h.create(TemplateItem(parent: ItemID.file(parentDirId: "", cipherName: "x.c9r"), name: "a.txt"))
        }
        XCTAssertEqual(h.fpStore.count("put"), 0)
    }

    func testCreateFolderThatAlreadyExistsCollidesOrLinks() async throws {
        let existing = try await h.mkdir("Shared")
        h.fpStore.resetCounts()
        await expectFPError(.filenameCollision) { try await self.h.createFolder("Shared") }
        // Re-import after a domain reset: link to the folder that is already there.
        let linked = try await h.createFolder("Shared", options: .mayAlreadyExist)
        XCTAssertEqual(linked.itemIdentifier, ItemID.directory(dirId: existing.dirId!, parentDirId: ""))
        XCTAssertEqual(h.fpStore.count("put"), 0, "linking writes nothing")
        // A file of that name can't be linked as a folder.
        try await h.putFile("report", "file, not folder")
        await expectFPError(.filenameCollision) { try await self.h.createFolder("report", options: .mayAlreadyExist) }
        let names = try await rootNames()
        XCTAssertEqual(names, ["Shared", "report"])
    }

    func testCreateFileThatAlreadyExistsCollidesLinksOrKeepsBoth() async throws {
        try await h.putFile("photo.jpg", "12345")
        h.fpStore.resetCounts()
        await expectFPError(.filenameCollision) { try await self.h.createFile("photo.jpg", "abcde") }
        XCTAssertEqual(h.fpStore.count("put"), 0)

        // Re-import of the same file (same size): linked, nothing uploaded.
        let linked = try await h.createFile("photo.jpg", "abcde", options: .mayAlreadyExist)
        XCTAssertEqual(linked.filename, "photo.jpg")
        XCTAssertEqual(h.fpStore.count("put"), 0)
        let kept = try await text(linked.itemIdentifier)
        XCTAssertEqual(kept, "12345", "the remote copy is never overwritten")

        // Re-import with different contents: keep both as a conflict copy.
        let copy = try await h.createFile("photo.jpg", "a different, longer body", options: .mayAlreadyExist)
        XCTAssertTrue(copy.filename.hasPrefix("photo (Conflict from Test iPhone "), copy.filename)
        XCTAssertTrue(copy.filename.hasSuffix(").jpg"))
        let copyText = try await text(copy.itemIdentifier)
        XCTAssertEqual(copyText, "a different, longer body")
        XCTAssertEqual(h.signals.value, 1)
        let names = try await rootNames()
        XCTAssertEqual(names.count, 2)

        // An existing folder of that name is never "linked" as a file.
        try await h.mkdir("album")
        await expectFPError(.filenameCollision) { try await self.h.createFile("album", "x", options: .mayAlreadyExist) }
    }

    func testCreateRaceWithAnotherDeviceSavesAConflictCopy() async throws {
        // Another device creates the same name between our check and our PUT.
        let other = try await h.otherDevice()
        let store = h.fpStore
        let fired = Box(false)
        let scratch = h.scratch
        store.beforeConditionalPut = { key, condition in
            guard condition == .ifNoneMatch, !fired.value, !key.hasSuffix("dir.c9r") else { return }
            fired.value = true
            let sem = DispatchSemaphore(value: 0)
            Task {
                let url = scratch.appendingPathComponent(UUID().uuidString)
                try? Data("theirs".utf8).write(to: url)
                _ = try? await other.createOrOverwriteFile(parentDirId: "", cleartextName: "race.txt", contentsURL: url, condition: .none)
                sem.signal()
            }
            sem.wait()
        }
        let ours = try await h.createFile("race.txt", "ours")
        XCTAssertTrue(fired.value)
        XCTAssertTrue(ours.filename.hasPrefix("race (Conflict from Test iPhone"), ours.filename)
        let oursText = try await text(ours.itemIdentifier)
        XCTAssertEqual(oursText, "ours")
        let theirs = try await h.child("race.txt")
        let theirsText = try await text(theirs.itemIdentifier)
        XCTAssertEqual(theirsText, "theirs", "the other device's file is never overwritten")
        XCTAssertGreaterThan(h.signals.value, 0)
    }

    // MARK: Modify

    func testModifyContentsUsesIfMatchAndKeepsTheId() async throws {
        let file = try await h.createFile("doc.txt", "v1")
        let updated = try await h.modify(file, fields: [.contents], contents: h.tempFile("version two"))
        XCTAssertEqual(updated.itemIdentifier, file.itemIdentifier)
        XCTAssertNotEqual(updated.itemVersion?.contentVersion, file.itemVersion?.contentVersion)
        let body = try await text(file.itemIdentifier)
        XCTAssertEqual(body, "version two")
    }

    func testModifyContentsChangedElsewhereSavesAConflictCopy() async throws {
        let file = try await h.createFile("budget.csv", "a,b")
        let node = try await rootNode("budget.csv")
        let other = try await h.otherDevice()
        _ = try await other.createOrOverwriteFile(parentDirId: "", cleartextName: "budget.csv", contentsURL: h.tempFile("their,edit"), condition: .none, replacing: node)

        let result = try await h.modify(file, base: file.itemVersion, fields: [.contents], contents: h.tempFile("my,edit"))
        XCTAssertEqual(result.filename, "budget.csv", "Files gets the server's version back")
        let server = try await text(file.itemIdentifier)
        XCTAssertEqual(server, "their,edit", "never overwritten")
        let names = try await rootNames()
        XCTAssertEqual(names.count, 2)
        let copy = try XCTUnwrap(names.first { $0.hasPrefix("budget (Conflict from Test iPhone") })
        let copyItem = try await h.child(copy)
        let copyText = try await text(copyItem.itemIdentifier)
        XCTAssertEqual(copyText, "my,edit")
        XCTAssertGreaterThan(h.signals.value, 0)
    }

    func testModifyWithoutRelevantFieldsIsANoOp() async throws {
        let file = try await h.createFile("same.txt", "x")
        let folder = try await h.createFolder("Same")
        h.fpStore.resetCounts()
        let a = try await h.modify(file, fields: [.lastUsedDate])
        XCTAssertEqual(a.itemIdentifier, file.itemIdentifier)
        let b = try await h.modify(folder, fields: [.tagData])
        XCTAssertEqual(b.itemIdentifier, folder.itemIdentifier)
        XCTAssertEqual(h.fpStore.count("put"), 0)
        XCTAssertEqual(h.fpStore.count("delete"), 0)
        await expectFPError(.noSuchItem) { try await self.h.modify(VaultItem.root(displayName: "x"), fields: [.filename]) }
        await expectFPError(.noSuchItem) { try await self.h.modify(TemplateItem(id: NSFileProviderItemIdentifier("junk"), parent: .rootContainer, name: "j"), fields: [.filename]) }
        await expectFPError(.noSuchItem) { try await self.h.modify(TemplateItem(id: ItemID.file(parentDirId: "", cipherName: "gone.c9r"), parent: .rootContainer, name: "g"), fields: [.filename]) }
    }

    func testRenameFileInPlace() async throws {
        let file = try await h.createFile("a.txt", "content")
        let renamed = try await h.modify(TemplateItem.moved(file, name: "b.txt"), fields: [.filename])
        XCTAssertEqual(renamed.filename, "b.txt")
        XCTAssertEqual(renamed.itemIdentifier, file.itemIdentifier)
        let names = try await rootNames()
        XCTAssertEqual(names, ["b.txt"])
        let b = try await h.child("b.txt")
        let body = try await text(b.itemIdentifier)
        XCTAssertEqual(body, "content")
        await expectFPError(.noSuchItem) { try await self.h.item(file.itemIdentifier) }
    }

    func testRenameOntoAnExistingNameCollidesAndChangesNothing() async throws {
        let a = try await h.createFile("a.txt", "A")
        _ = try await h.createFile("b.txt", "B")
        let folder = try await h.createFolder("F")
        _ = try await h.createFolder("G")
        let before = h.fpStore.objects
        await expectFPError(.filenameCollision) { try await self.h.modify(TemplateItem.moved(a, name: "b.txt"), fields: [.filename]) }
        await expectFPError(.filenameCollision) { try await self.h.modify(TemplateItem.moved(folder, name: "G"), fields: [.filename]) }
        XCTAssertEqual(h.fpStore.objects, before, "nothing written on a collision")
    }

    func testMoveFileAndFolderAcrossFolders() async throws {
        let src = try await h.createFolder("src")
        let dst = try await h.createFolder("dst")
        let file = try await h.createFile("f.txt", "moving", in: src.itemIdentifier)
        let moved = try await h.modify(TemplateItem.moved(file, to: dst.itemIdentifier), fields: [.parentItemIdentifier])
        XCTAssertEqual(moved.parentItemIdentifier, dst.itemIdentifier)
        let srcNames = try await h.names(src.itemIdentifier)
        XCTAssertEqual(srcNames, [])
        let movedItem = try await h.child("f.txt", of: dst.itemIdentifier)
        let body = try await text(movedItem.itemIdentifier)
        XCTAssertEqual(body, "moving")

        // A folder with contents moves as one marker: children keep their ciphertext.
        let inner = try await h.createFolder("inner", in: src.itemIdentifier)
        _ = try await h.createFile("deep.txt", "deep", in: inner.itemIdentifier)
        guard case .directory(let innerId, _)? = parsed(inner.itemIdentifier) else { return XCTFail() }
        let childKeys = h.fpStore.keys.filter { $0.contains(try! DirLayoutProbe.prefix(h.session, innerId)) }
        let movedFolder = try await h.modify(TemplateItem.moved(inner, to: dst.itemIdentifier, name: "inner renamed"), fields: [.parentItemIdentifier, .filename])
        XCTAssertEqual(movedFolder.itemIdentifier, inner.itemIdentifier, "system keeps the id it asked about")
        XCTAssertEqual(movedFolder.filename, "inner renamed")
        XCTAssertTrue(childKeys.allSatisfy { h.fpStore.objects[$0] != nil }, "children were not rewritten")
        let dstNames = try await h.names(dst.itemIdentifier)
        XCTAssertEqual(dstNames, ["f.txt", "inner renamed"])
        let newInner = try await h.child("inner renamed", of: dst.itemIdentifier)
        XCTAssertEqual(newInner.itemIdentifier, ItemID.directory(dirId: innerId, parentDirId: try dirId(dst)), "dirId is stable; the parent part changes")
        let deep = try await h.child("deep.txt", of: newInner.itemIdentifier)
        let deepText = try await text(deep.itemIdentifier)
        XCTAssertEqual(deepText, "deep")
    }

    func testFolderRenameInPlaceKeepsItsIdentifier() async throws {
        let folder = try await h.createFolder("Old")
        _ = try await h.createFile("x.txt", "x", in: folder.itemIdentifier)
        let renamed = try await h.modify(TemplateItem.moved(folder, name: "New"), fields: [.filename])
        XCTAssertEqual(renamed.itemIdentifier, folder.itemIdentifier)
        let listed = try await h.child("New")
        XCTAssertEqual(listed.itemIdentifier, folder.itemIdentifier, "folder ids survive a rename")
        let names = try await h.names(folder.itemIdentifier)
        XCTAssertEqual(names, ["x.txt"])
        XCTAssertEqual(h.signals.value, 0, "no retire needed when the id didn't change")
    }

    func testFolderCannotMoveIntoItself() async throws {
        let a = try await h.createFolder("a")
        let b = try await h.createFolder("b", in: a.itemIdentifier)
        let c = try await h.createFolder("c", in: b.itemIdentifier)
        for target in [a, c] {
            do {
                _ = try await h.modify(TemplateItem.moved(a, to: target.itemIdentifier), fields: [.parentItemIdentifier])
                XCTFail("moved into itself")
            } catch {
                XCTAssertEqual((error as NSError).code, NSFileWriteInvalidFileNameError)
            }
        }
        let names = try await rootNames()
        XCTAssertEqual(names, ["a"])
    }

    func testRenameAndEditInOneStep() async throws {
        let file = try await h.createFile("draft.txt", "v1")
        let result = try await h.modify(TemplateItem.moved(file, name: "final.txt"), base: file.itemVersion,
                                        fields: [.filename, .contents], contents: h.tempFile("v2"))
        XCTAssertEqual(result.filename, "final.txt")
        let names = try await rootNames()
        XCTAssertEqual(names, ["final.txt"], "never two copies of our own edit")
        let final = try await h.child("final.txt")
        let body = try await text(final.itemIdentifier)
        XCTAssertEqual(body, "v2")

        _ = try await h.createFile("taken.txt", "t")
        let current = try await h.child("final.txt")
        await expectFPError(.filenameCollision) {
            try await self.h.modify(TemplateItem.moved(current, name: "taken.txt"), fields: [.filename, .contents], contents: self.h.tempFile("v3"))
        }
    }

    func testRenameAndEditKeepsTheOriginalWhenItChangedElsewhere() async throws {
        let file = try await h.createFile("shared.txt", "v1")
        let node = try await rootNode("shared.txt")
        let other = try await h.otherDevice()
        _ = try await other.createOrOverwriteFile(parentDirId: "", cleartextName: "shared.txt", contentsURL: h.tempFile("theirs"), condition: .none, replacing: node)
        _ = try await h.modify(TemplateItem.moved(file, name: "mine.txt"), base: file.itemVersion, fields: [.filename, .contents], contents: h.tempFile("mine"))
        let names = try await rootNames()
        XCTAssertEqual(names, ["mine.txt", "shared.txt"], "the other device's edit stays")
    }

    // MARK: Delete and Trash

    func testDeleteMovesToCryptoMakoTrashThenDeletesForGood() async throws {
        let file = try await h.createFile("old.txt", "bye")
        try await h.delete(file.itemIdentifier)
        var names = try await rootNames()
        XCTAssertEqual(names, [VaultSession.trashFolderName])
        let trashed = try await h.session.list(dirId: try await trashID)
        XCTAssertEqual(trashed.map(\.cleartextName), ["old.txt"])
        // Deleting inside the trash is permanent.
        let objectCount = h.fpStore.keys.count
        try await h.delete(ItemIdentifier.of(trashed[0]).nsID)
        let left = try await h.session.list(dirId: try await trashID)
        XCTAssertTrue(left.isEmpty)
        XCTAssertLessThan(h.fpStore.keys.count, objectCount, "ciphertext removed from the bucket")
        // Deleting the trash folder itself empties it for good.
        let folder = try await h.createFolder("tmp")
        _ = try await h.createFile("t.txt", "t", in: folder.itemIdentifier)
        try await h.delete(folder.itemIdentifier)
        let trashItem = try await h.child(VaultSession.trashFolderName)
        try await h.delete(trashItem.itemIdentifier)
        names = try await rootNames()
        XCTAssertEqual(names, [])
    }

    func testTrashNameCollisionsGetNumbered() async throws {
        let a = try await h.createFolder("A")
        let b = try await h.createFolder("B")
        let one = try await h.createFile("report.pdf", "1", in: a.itemIdentifier)
        let two = try await h.createFile("report.pdf", "2", in: b.itemIdentifier)
        let three = try await h.createFile("report.pdf", "3")
        try await h.delete(one.itemIdentifier)
        try await h.delete(two.itemIdentifier)
        try await h.delete(three.itemIdentifier)
        let inTrash = try await h.session.list(dirId: try await trashID).map(\.cleartextName).sorted()
        XCTAssertEqual(inTrash, ["report 2.pdf", "report 3.pdf", "report.pdf"])
    }

    func testReparentToTheSystemTrashMovesIntoCryptoMakoTrash() async throws {
        let file = try await h.createFile("x.txt", "x")
        let folder = try await h.createFolder("Dir")
        let movedFile = try await h.modify(TemplateItem.moved(file, to: .trashContainer), fields: [.parentItemIdentifier])
        XCTAssertEqual(movedFile.itemIdentifier, file.itemIdentifier)
        let movedFolder = try await h.modify(TemplateItem.moved(folder, to: .trashContainer), fields: [.parentItemIdentifier])
        XCTAssertEqual(movedFolder.contentType, .folder)
        let inTrash = try await h.session.list(dirId: try await trashID).map(\.cleartextName).sorted()
        XCTAssertEqual(inTrash, ["Dir", "x.txt"])
        let names = try await rootNames()
        XCTAssertEqual(names, [VaultSession.trashFolderName], "nothing deleted from the bucket")
        await expectFPError(.noSuchItem) {
            try await self.h.modify(TemplateItem(id: NSFileProviderItemIdentifier("junk"), parent: .trashContainer, name: "j"), fields: [.parentItemIdentifier])
        }
    }

    func testDeleteOfAFileChangedElsewhereIsRejected() async throws {
        let file = try await h.createFile("keep-me.txt", "v1")
        let node = try await rootNode("keep-me.txt")
        let other = try await h.otherDevice()
        _ = try await other.createOrOverwriteFile(parentDirId: "", cleartextName: "keep-me.txt", contentsURL: h.tempFile("v2"), condition: .none, replacing: node)
        await expectFPError(.deletionRejected) { try await self.h.delete(file.itemIdentifier, base: file.itemVersion!) }
        let names = try await rootNames()
        XCTAssertEqual(names, ["keep-me.txt"])
        await expectFPError(.noSuchItem) { try await self.h.delete(.rootContainer) }
        await expectFPError(.noSuchItem) { try await self.h.delete(NSFileProviderItemIdentifier("junk")) }
    }

    // MARK: Fail closed

    func testLockedVaultRefusesEveryWrite() async throws {
        let file = try await h.createFile("a.txt", "a")
        let folder = try await h.createFolder("F")
        let before = h.fpStore.objects
        h.unlockError.value = NSFileProviderError(.notAuthenticated)
        h.rebuild()
        await expectFPError(.notAuthenticated) { try await self.h.createFile("b.txt", "b") }
        await expectFPError(.notAuthenticated) { try await self.h.createFolder("G") }
        await expectFPError(.notAuthenticated) { try await self.h.modify(file, fields: [.contents], contents: self.h.tempFile("x")) }
        await expectFPError(.notAuthenticated) { try await self.h.modify(TemplateItem.moved(folder, name: "H"), fields: [.filename]) }
        await expectFPError(.notAuthenticated) { try await self.h.modify(TemplateItem.moved(file, to: .trashContainer), fields: [.parentItemIdentifier]) }
        await expectFPError(.notAuthenticated) { try await self.h.delete(file.itemIdentifier) }
        await expectFPError(.notAuthenticated) { try await self.h.item(folder.itemIdentifier) }
        await expectFPError(.notAuthenticated) { try await self.h.fetch(file.itemIdentifier) }
        XCTAssertEqual(h.fpStore.objects, before, "a locked vault never writes")
    }

    func testS3FailuresPartWayReportErrorsNeverSuccess() async throws {
        // Create a file: the content PUT fails.
        h.fpStore.failWhen = { op, _ in op == "put" ? ObjectStoreError.accessDenied("403 read-only key") : nil }
        do { _ = try await h.createFile("a.txt", "a"); XCTFail("must fail") } catch {}
        do { _ = try await h.createFolder("F"); XCTFail("must fail") } catch {}
        h.fpStore.failWhen = nil
        var names = try await rootNames()
        XCTAssertEqual(names, [], "no half-created entries are listed")

        // Create a folder: its second object (dir.c9r after dirid.c9r, or the reverse) fails.
        let puts = Box(0)
        h.fpStore.failWhen = { op, _ in
            guard op == "put" else { return nil }
            puts.value += 1
            return puts.value >= 2 ? ObjectStoreError.unavailable("503") : nil
        }
        do { _ = try await h.createFolder("Half"); XCTFail("must fail") } catch {}
        h.fpStore.failWhen = nil

        // Delete from the trash: a DELETE fails part way through a folder.
        let folder = try await h.createFolder("Big")
        for i in 0..<5 { _ = try await h.createFile("f\(i).txt", "\(i)", in: folder.itemIdentifier) }
        try await h.delete(folder.itemIdentifier)
        let trash = try await h.child(VaultSession.trashFolderName)
        let big = try await h.child("Big", of: trash.itemIdentifier)
        let deletes = Box(0)
        h.fpStore.failWhen = { op, _ in
            guard op == "delete" else { return nil }
            deletes.value += 1
            return deletes.value == 3 ? ObjectStoreError.unavailable("503") : nil
        }
        do { try await h.delete(big.itemIdentifier); XCTFail("must fail") } catch {}
        h.fpStore.failWhen = nil
        names = try await h.names(trash.itemIdentifier)
        XCTAssertEqual(names, ["Big"], "the folder stays listed until it is really gone")

        // Rename where the move fails: the old name stays.
        let file = try await h.createFile("stay.txt", "s")
        h.fpStore.failWhen = { op, _ in op == "put" || op == "delete" ? ObjectStoreError.unavailable("503") : nil }
        do { _ = try await h.modify(TemplateItem.moved(file, name: "moved.txt"), fields: [.filename]); XCTFail("must fail") } catch {}
        do { _ = try await h.modify(file, fields: [.contents], contents: h.tempFile("new")); XCTFail("must fail") } catch {}
        h.fpStore.failWhen = nil
        let stay = try await h.child("stay.txt")
        let body = try await text(stay.itemIdentifier)
        XCTAssertEqual(body, "s")
    }

    // MARK: helpers

    private func rootNode(_ name: String) async throws -> VaultNode {
        guard let node = try await h.session.list(dirId: "").first(where: { $0.cleartextName == name }) else { throw FPTestError.noResult }
        return node
    }

    private func dirId(_ item: NSFileProviderItem) throws -> String {
        guard case .directory(let id, _)? = parsed(item.itemIdentifier) else { throw FPTestError.noResult }
        return id
    }
}

extension ItemIdentifier {
    var nsID: NSFileProviderItemIdentifier { NSFileProviderItemIdentifier(rawValue) }
}

enum DirLayoutProbe {
    static func prefix(_ session: VaultSession, _ dirId: String) throws -> String {
        try session.withCryptor { try DirLayout.ciphertextDirectoryPrefix(prefix: session.location.prefix, cryptor: session.cryptor, dirId: dirId) }
    }
}

