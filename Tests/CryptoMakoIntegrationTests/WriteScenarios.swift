import CryptoMakoS3
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Write-path scenarios shared by the FakeS3 (always) and MinIO (opt-in) suites:
/// conditional writes, multipart, server-side copy, conflict copies and
/// Windows-style unpadded names over a real S3ObjectStore.
enum WriteScenarios {
    static func conditionalPuts(_ store: S3ObjectStore, prefix: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let key = prefix + "cond/obj"
        let tag1 = try await store.putObject(key: key, data: Data("one".utf8), condition: .ifNoneMatch)
        XCTAssertNotNil(tag1, "PUT returns the ETag", file: file, line: line)
        await expectPrecondition(file: file, line: line) {
            _ = try await store.putObject(key: key, data: Data("two".utf8), condition: .ifNoneMatch)
        }
        let tag2 = try await store.putObject(key: key, data: Data("three".utf8), condition: .ifMatch(tag1 ?? ""))
        XCTAssertNotEqual(tag1, tag2, file: file, line: line)
        await expectPrecondition(file: file, line: line) {
            _ = try await store.putObject(key: key, data: Data("stale".utf8), condition: .ifMatch(tag1 ?? ""))
        }
        await expectPrecondition(file: file, line: line) {
            _ = try await store.putObject(key: prefix + "cond/missing", data: Data(), condition: .ifMatch("nope"))
        }
        let body = try await store.getObject(key: key)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "three", file: file, line: line)
        try await store.verify(.ifMatch(tag2 ?? ""), key: key)
        await expectPrecondition(file: file, line: line) { try await store.verify(.ifNoneMatch, key: key) }
    }

    static func multipart(_ store: S3ObjectStore, prefix: String, size: Int, scratch: URL, file: StaticString = #filePath, line: UInt = #line) async throws {
        let url = scratch.appendingPathComponent("big-\(UUID().uuidString)")
        var data = Data(count: size)
        for i in stride(from: 0, to: size, by: 4096) { data[i] = UInt8(truncatingIfNeeded: i / 4096) }
        try data.write(to: url)
        let key = prefix + "mp/big"
        let tag = try await store.putObject(key: key, from: url, condition: .ifNoneMatch)
        XCTAssertNotNil(tag, file: file, line: line)
        let back = try await store.getObject(key: key)
        XCTAssertEqual(back, data, "parts reassemble in order", file: file, line: line)
        await expectPrecondition(file: file, line: line) {
            _ = try await store.putObject(key: key, from: url, condition: .ifNoneMatch)
        }
        _ = try await store.putObject(key: key, from: url, condition: .ifMatch(tag ?? ""))
    }

    static func copy(_ store: S3ObjectStore, prefix: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await store.putObject(key: prefix + "cp/a b+c", data: Data("payload".utf8))
        try await store.copyObject(from: prefix + "cp/a b+c", to: prefix + "cp/dest", condition: .ifNoneMatch)
        let copied = try await store.getObject(key: prefix + "cp/dest")
        XCTAssertEqual(String(decoding: copied, as: UTF8.self), "payload", file: file, line: line)
        await expectPrecondition(file: file, line: line) {
            try await store.copyObject(from: prefix + "cp/a b+c", to: prefix + "cp/dest", condition: .ifNoneMatch)
        }
    }

    /// Vault level: a stale edit becomes a conflict copy; unpadded names stay usable.
    static func vaultConflictsAndUnpaddedNames(_ store: S3ObjectStore, location: VaultLocation, scratch: URL, file: StaticString = #filePath, line: UInt = #line) async throws {
        let session = try await VaultCreator.create(store: store, location: location, passphrase: VaultRoundTrip.password)
        func temp(_ text: String) throws -> URL {
            let url = scratch.appendingPathComponent(UUID().uuidString)
            try Data(text.utf8).write(to: url)
            return url
        }
        func read(_ node: VaultNode) async throws -> String {
            let out = scratch.appendingPathComponent(UUID().uuidString)
            try await session.fetch(node: node, to: out)
            return String(decoding: try Data(contentsOf: out), as: UTF8.self)
        }

        // Concurrent edit -> conflict copy, original untouched.
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: try temp("v1"), condition: .ifNoneMatch)
        let seen = try await session.resolveFile(cleartextPath: "/notes.txt")
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: try temp("other device"), replacing: seen)
        do {
            _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "notes.txt", contentsURL: try temp("mine"),
                                                        condition: .ifMatch(seen.eTag ?? ""), replacing: seen)
            XCTFail("stale If-Match must fail", file: file, line: line)
        } catch ObjectStoreError.preconditionFailed {
            _ = try await session.saveConflictCopy(parentDirId: "", originalName: "notes.txt", contentsURL: try temp("mine"), device: "Test iPhone")
        }
        let names = try await session.list(dirId: "").map(\.cleartextName)
        XCTAssertEqual(names.count, 2, "\(names)", file: file, line: line)
        XCTAssertTrue(names.contains { $0.hasPrefix("notes (Conflict from Test iPhone ") && $0.hasSuffix(").txt") }, "\(names)", file: file, line: line)
        let original = try await read(try await session.resolveFile(cleartextPath: "/notes.txt"))
        XCTAssertEqual(original, "other device", file: file, line: line)

        // Windows-style unpadded name (moved with raw S3 calls, as Windows stored it).
        let padded = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "hello.txt", contentsURL: try temp("win"))
        XCTAssertTrue(padded.cipherName.hasSuffix("=.c9r"), padded.cipherName, file: file, line: line)
        let unpaddedKey = padded.ciphertextKey.replacingOccurrences(of: padded.cipherName, with: CipherNames.unpaddedStem(padded.cipherName) + ".c9r")
        try await store.copyObject(from: padded.ciphertextKey, to: unpaddedKey, condition: .ifNoneMatch)
        try await store.deleteObject(key: padded.ciphertextKey)
        let node = try await session.resolveFile(cleartextPath: "/hello.txt")
        XCTAssertEqual(node.ciphertextKey, unpaddedKey, file: file, line: line)
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "hello.txt", contentsURL: try temp("edited"),
                                                    condition: .ifMatch(node.eTag ?? ""), replacing: node)
        let edited = try await read(try await session.resolveFile(cleartextPath: "/hello.txt"))
        XCTAssertEqual(edited, "edited", file: file, line: line)
        await expectMissing(store, padded.ciphertextKey, file: file, line: line)

        // Twin: padded copy appears again; one entry shown; deleting it leaves the unpadded one.
        try await store.copyObject(from: unpaddedKey, to: padded.ciphertextKey, condition: .ifNoneMatch)
        let twins = try await session.list(dirId: "").filter { $0.cleartextName == "hello.txt" }
        XCTAssertEqual(twins.count, 1, file: file, line: line)
        XCTAssertEqual(twins.first?.ciphertextKey, padded.ciphertextKey, file: file, line: line)
        try await session.deleteFile(node: twins[0])
        let left = try await session.resolveFile(cleartextPath: "/hello.txt")
        XCTAssertEqual(left.ciphertextKey, unpaddedKey, file: file, line: line)

        // Rename the unpadded one: stored key removed, padded new key written.
        let renamed = try await session.moveNode(left, toParentDirId: "", newName: "renamed.txt")
        XCTAssertTrue(CipherNames.isCanonical(renamed.cipherName), file: file, line: line)
        await expectMissing(store, unpaddedKey, file: file, line: line)
        let renamedText = try await read(renamed)
        XCTAssertEqual(renamedText, "edited", file: file, line: line)
    }

    static func expectPrecondition(file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected preconditionFailed", file: file, line: line)
        } catch ObjectStoreError.preconditionFailed {
        } catch {
            XCTFail("expected preconditionFailed, got \(error)", file: file, line: line)
        }
    }

    static func expectMissing(_ store: S3ObjectStore, _ key: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await store.headObject(key: key)
            XCTFail("\(key) should be gone", file: file, line: line)
        } catch {}
    }
}
