import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import XCTest

@testable import CryptoMakoFileProviderKit

/// Files-level interop: vaults made by macOS and stock Cryptomator are served through the
/// extension, and what iOS writes through the extension opens with the Mac's rules
/// (padded names, dirid.c9r, .c9s long names). Plus one MinIO round trip (opt-in).
final class FPInteropTests: XCTestCase {
    static let interop = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/interop")

    private var harnesses: [FPHarness] = []
    private var copies: [URL] = []

    override func tearDown() async throws {
        for h in harnesses {
            XCTAssertEqual(h.extraCompletions.value, 0)
            h.cleanUp()
        }
        for url in copies { try? FileManager.default.removeItem(at: url) }
    }

    private func password(_ platform: String) throws -> String {
        try String(contentsOf: Self.interop.appendingPathComponent("\(platform)/PASSWORD.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A scratch copy of a fixture vault (never write into fixtures/).
    private func serve(_ platform: String) async throws -> (FPHarness, URL) {
        let source = Self.interop.appendingPathComponent("\(platform)/vault")
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent("vault.cryptomator").path) else {
            throw XCTSkip("fixtures/interop/\(platform) missing")
        }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("cm-fp-interop-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: copy)
        copies.append(copy)
        let store = DirectoryObjectStore(root: copy)
        let session = try await VaultSession.unlock(location: .local(), passphrase: password(platform), store: store)
        let h = FPHarness(store: store, location: .local(), session: session, vaultName: platform)
        harnesses.append(h)
        return (h, copy)
    }

    private func allFiles(_ root: URL) -> [String] {
        let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        var out: [String] = []
        while let url = e?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                out.append(String(url.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1)))
            }
        }
        return out.sorted()
    }

    func testMacVaultBrowsesThroughFiles() async throws {
        let (h, _) = try await serve("macos")
        let root = try await h.list().items
        let longName = String(repeating: "n", count: 180) + ".txt"
        XCTAssertEqual(Set(root.map(\.filename)), ["hello.txt", "café résumé.txt", longName, "notes", "bin"])
        let hello = try await h.child("hello.txt")
        let helloData = try await h.fetch(hello.itemIdentifier).data
        XCTAssertEqual(String(decoding: helloData, as: UTF8.self), "hello cryptomako\n")
        let long = try await h.child(longName)
        let longData = try await h.fetch(long.itemIdentifier).data
        XCTAssertEqual(String(decoding: longData, as: UTF8.self), "shortened-name check\n")
        let notes = try await h.child("notes")
        let todo = try await h.child("todo.md", of: notes.itemIdentifier)
        XCTAssertEqual(todo.parentItemIdentifier, notes.itemIdentifier)
        let todoData = try await h.fetch(todo.itemIdentifier).data
        XCTAssertEqual(String(decoding: todoData, as: UTF8.self), "buy milk\nwalk the dog\n")
        XCTAssertEqual(todo.documentSize??.intValue, todoData.count)
    }

    func testStockCryptomatorVaultBrowsesThroughFiles() async throws {
        let (h, _) = try await serve("cryptomator")
        var queue: [NSFileProviderItemIdentifier] = [.rootContainer]
        var files = 0
        while let container = queue.first {
            queue.removeFirst()
            for item in try await h.list(container).items {
                XCTAssertEqual(item.parentItemIdentifier, container)
                if item.contentType == .folder {
                    queue.append(item.itemIdentifier)
                } else {
                    let (data, fetched) = try await h.fetch(item.itemIdentifier)
                    XCTAssertEqual(fetched.documentSize??.intValue, data.count, item.filename)
                    files += 1
                }
            }
        }
        XCTAssertGreaterThan(files, 0)
    }

    func testWhatIOSWritesOpensWithTheMacRules() async throws {
        let (h, dir) = try await serve("macos")
        let before = Set(allFiles(dir))
        let longName = String(repeating: "L", count: 200) + ".txt"
        _ = try await h.createFile("from-ios.txt", "written on iPhone")
        let folder = try await h.createFolder("ios folder")
        _ = try await h.createFile("inner.txt", "inside", in: folder.itemIdentifier)
        _ = try await h.createFile(longName, "long one")
        let notes = try await h.child("notes")
        _ = try await h.createFile("added.md", "to the Mac's folder", in: notes.itemIdentifier)

        // Open it fresh, the way the Mac app would.
        let reopened = try await VaultSession.unlock(location: .local(), passphrase: password("macos"), store: DirectoryObjectStore(root: dir))
        let listed = try await reopened.listRecursive(at: "/", maxEntries: 100)
        let paths = Set(listed.map(\.0))
        for path in ["/from-ios.txt", "/ios folder", "/ios folder/inner.txt", "/" + longName, "/notes/added.md", "/hello.txt"] {
            XCTAssertTrue(paths.contains(path) || paths.contains(path + "/"), "missing \(path) in \(paths.sorted())")
        }
        let inner = try await reopened.cat(cleartextPath: "/ios folder/inner.txt")
        XCTAssertEqual(String(decoding: inner, as: UTF8.self), "inside")
        let long = try await reopened.cat(cleartextPath: "/" + longName)
        XCTAssertEqual(String(decoding: long, as: UTF8.self), "long one")

        let added = Set(allFiles(dir)).subtracting(before)
        XCTAssertFalse(added.contains { $0.contains("from-ios") || $0.contains("ios folder") || $0.contains("LLLL") }, "no cleartext names on disk")
        // Folder: a dir.c9r marker in the parent plus a dirid.c9r backup in its own directory.
        XCTAssertTrue(added.contains { $0.hasSuffix(".c9r/dir.c9r") }, "\(added)")
        let folderNode = try XCTUnwrap(listed.first { $0.0 == "/ios folder" || $0.0 == "/ios folder/" }?.1)
        let ownPrefix = try DirLayoutProbe.prefix(reopened, try XCTUnwrap(folderNode.dirId))
        XCTAssertTrue(added.contains(ownPrefix + "dirid.c9r"), "dirid.c9r at \(ownPrefix)")
        // Long name: .c9s folder with name.c9s and contents.c9r.
        XCTAssertTrue(added.contains { $0.hasSuffix(".c9s/name.c9s") })
        XCTAssertTrue(added.contains { $0.hasSuffix(".c9s/contents.c9r") })
        // Every encrypted name is padded base64url.
        for path in added {
            let parts = path.split(separator: "/").map(String.init)
            for part in parts where part.hasSuffix(".c9r") && part != "dir.c9r" && part != "dirid.c9r" && part != "contents.c9r" {
                XCTAssertEqual(part.dropLast(4).count % 4, 0, "padded: \(part)")
            }
        }
    }

    // MARK: MinIO (opt-in, same env as MinIOIntegrationTests)

    func testFileProviderRoundTripOnMinIO() async throws {
        let e = ProcessInfo.processInfo.environment
        guard e["CRYPTOMAKO_S3_IT"] == "1" || e["CRYPTOMAKO_S3_IT_ENDPOINT"] != nil,
              let raw = e["CRYPTOMAKO_S3_IT_ENDPOINT"], let endpoint = URL(string: raw),
              let bucket = e["CRYPTOMAKO_S3_IT_BUCKET"], let ak = e["CRYPTOMAKO_S3_IT_ACCESS_KEY"],
              let sk = e["CRYPTOMAKO_S3_IT_SECRET_KEY"]
        else { throw XCTSkip("MinIO not configured (scripts/coverage.sh --integration)") }
        let prefix = "it-fp-\(UUID().uuidString.lowercased())/"
        func makeStore() -> S3ObjectStore {
            S3ObjectStore(settings: S3Settings(endpoint: endpoint, region: "us-east-1", bucket: bucket, accessKey: ak, secretKey: sk, pathStyle: true),
                          session: URLSession(configuration: .ephemeral),
                          putRetry: PutRetryPolicy(maxAttempts: 2, baseDelay: 0, maxDelay: 0))
        }
        let location = VaultLocation(endpoint: endpoint, region: "us-east-1", bucket: bucket, prefix: prefix, accessKey: ak)
        let store = makeStore()
        defer {
            let cleanup = makeStore()
            let sem = DispatchSemaphore(value: 0)
            Task {
                var queue = [prefix]
                while let p = queue.popLast() {
                    guard let listing = try? await cleanup.listImmediate(prefix: p) else { continue }
                    for o in listing.objects { try? await cleanup.deleteObject(key: o.key) }
                    queue += listing.commonPrefixes
                }
                sem.signal()
            }
            sem.wait()
        }
        let session = try await VaultCreator.create(store: store, location: location, passphrase: FPHarness.passphrase)
        let h = FPHarness(store: store, location: location, session: session, vaultName: "MinIO")
        harnesses.append(h)

        let docs = try await h.createFolder("Docs")
        let sub = try await h.createFolder("2027", in: docs.itemIdentifier)
        let file = try await h.createFile("plan.txt", "minio body", in: sub.itemIdentifier)
        let long = try await h.createFile(String(repeating: "m", count: 190) + ".md", "long")
        let fetched = try await h.fetch(file.itemIdentifier).data
        XCTAssertEqual(String(decoding: fetched, as: UTF8.self), "minio body")
        _ = try await h.list()
        _ = try await h.list(docs.itemIdentifier)
        let anchor = try await h.requireAnchor()

        _ = try await h.modify(TemplateItem.moved(file, to: docs.itemIdentifier, name: "plan-final.txt"), fields: [.filename, .parentItemIdentifier])
        let edited = try await h.child("plan-final.txt", of: docs.itemIdentifier)
        _ = try await h.modify(edited, fields: [.contents], contents: h.tempFile("edited on minio"))
        try await h.delete(long.itemIdentifier)
        let other = try await h.otherDevice()
        try await h.putFile("from-other.txt", "hi", via: other)

        let batch = try await h.changes(from: anchor)
        XCTAssertTrue(batch.updatedNames.contains("from-other.txt"), "\(batch.updatedNames)")
        XCTAssertTrue(batch.updatedNames.contains(VaultSession.trashFolderName))
        let rootNames = try await h.names()
        XCTAssertEqual(rootNames, [VaultSession.trashFolderName, "Docs", "from-other.txt"].sorted())
        let finalItem = try await h.child("plan-final.txt", of: docs.itemIdentifier)
        let body = try await h.fetch(finalItem.itemIdentifier).data
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "edited on minio")
        // Ciphertext only on the bucket.
        var queue = [prefix]
        while let p = queue.popLast() {
            let listing = try await store.listImmediate(prefix: p)
            for o in listing.objects {
                XCTAssertFalse(o.key.contains("plan") || o.key.contains("Docs") || o.key.contains("mmmm"), o.key)
            }
            queue += listing.commonPrefixes
        }
    }
}

