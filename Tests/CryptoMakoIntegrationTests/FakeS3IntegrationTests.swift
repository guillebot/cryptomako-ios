import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Always-on integration tests: the real S3ObjectStore (SigV4, retries, error mapping)
/// against the in-process FakeS3, including failure injection.
final class FakeS3IntegrationTests: XCTestCase {
    private var scratch: URL!
    private let fake = FakeS3.shared

    override func setUpWithError() throws {
        fake.reset()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        fake.reset()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeStore(retry: PutRetryPolicy = PutRetryPolicy(maxAttempts: 3, baseDelay: 0, maxDelay: 0)) -> S3ObjectStore {
        S3ObjectStore(
            settings: S3Settings(
                endpoint: URL(string: "http://fake-s3.invalid")!,
                region: "us-east-1",
                bucket: "fake-bucket",
                accessKey: "AKIAFAKE",
                secretKey: "fake-secret",
                pathStyle: true
            ),
            session: FakeS3.session(),
            putRetry: retry
        )
    }

    private func location(_ prefix: String = "vault/") -> VaultLocation {
        VaultLocation(endpoint: URL(string: "http://fake-s3.invalid")!, region: "us-east-1", bucket: "fake-bucket", prefix: prefix, accessKey: "AKIAFAKE")
    }

    private func createVault(_ store: S3ObjectStore) async throws -> VaultSession {
        try await VaultCreator.create(store: store, location: location(), passphrase: VaultRoundTrip.password)
    }

    // MARK: Happy path

    func testFullRoundTripWithPaginatedListings() async throws {
        fake.pageSize = 2 // every listing spans several pages
        try await VaultRoundTrip.run(store: makeStore(), location: location(), scratch: scratch)
    }

    func testListingFollowsContinuationTokens() async throws {
        fake.pageSize = 2
        for i in 0..<5 { fake.setObject(Data([UInt8(i)]), key: "p/o\(i)") }
        fake.setObject(Data(), key: "p/sub/x")
        let listing = try await makeStore().listImmediate(prefix: "p/")
        XCTAssertEqual(listing.objects.count, 5)
        XCTAssertEqual(listing.commonPrefixes, ["p/sub/"])
    }

    // MARK: Retries

    func testPut5xxIsRetriedThenSucceeds() async throws {
        fake.fault = { $0.method == "PUT" && $0.attempt <= 2 ? .status(503, code: "SlowDown") : nil }
        try await makeStore().putObject(key: "k", data: Data("x".utf8))
        XCTAssertEqual(fake.object("k"), Data("x".utf8))
        XCTAssertEqual(fake.count("PUT"), 3)
    }

    func testPersistent5xxSurfacesUnavailableAndStoresNothing() async throws {
        fake.fault = { $0.method == "PUT" ? .status(500, code: "InternalError") : nil }
        do {
            try await makeStore().putObject(key: "k", data: Data("x".utf8))
            XCTFail("must fail")
        } catch ObjectStoreError.unavailable(let message) {
            XCTAssertTrue(message.contains("gave up after 3 attempts"), message)
        }
        XCTAssertNil(fake.object("k"))
    }

    func testPutTimeoutIsRetried() async throws {
        fake.fault = { $0.method == "PUT" && $0.attempt == 1 ? .urlError(.timedOut) : nil }
        try await makeStore().putObject(key: "k", data: Data("x".utf8))
        XCTAssertEqual(fake.count("PUT"), 2)
    }

    func testPersistentConnectionLossOnFileUploadSurfacesUnavailable() async throws {
        fake.fault = { $0.method == "PUT" ? .urlError(.networkConnectionLost) : nil }
        let file = scratch.appendingPathComponent("f")
        try Data(repeating: 1, count: 1000).write(to: file)
        do {
            try await makeStore().putObject(key: "k", from: file)
            XCTFail("must fail")
        } catch ObjectStoreError.unavailable {}
        XCTAssertNil(fake.object("k"))
    }

    func testStreamedFileUploadArrivesIntact() async throws {
        let file = scratch.appendingPathComponent("f")
        let payload = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: file)
        try await makeStore().putObject(key: "k", from: file)
        XCTAssertEqual(fake.object("k"), payload)
    }

    func testAccessDeniedIsNeverRetriedAndIsExplained() async throws {
        fake.fault = { $0.method == "PUT" ? .status(403, code: "AccessDenied") : nil }
        do {
            try await makeStore().putObject(key: "k", data: Data("x".utf8))
            XCTFail("must fail")
        } catch let error as ObjectStoreError {
            XCTAssertTrue(error.isAuthFailure)
            let text = S3ErrorExplainer.humanReadable(error, bucket: "fake-bucket")
            XCTAssertTrue(text.contains("isn't allowed to write"), text)
            XCTAssertFalse(text.contains("req-123"), "request IDs from the body are not echoed")
        }
        XCTAssertEqual(fake.count("PUT"), 1)
    }

    func testCancellationDuringRetryBackoffStopsPromptly() async throws {
        fake.fault = { $0.method == "PUT" ? .status(503, code: "SlowDown") : nil }
        let store = makeStore(retry: PutRetryPolicy(maxAttempts: 5, baseDelay: 3, maxDelay: 3))
        let started = Date()
        let task = Task { try await store.putObject(key: "k", data: Data("x".utf8)) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            try await task.value
            XCTFail("must be cancelled")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    // MARK: Create New Vault failures

    func testReadOnlyKeyCreatesNothing() async throws {
        fake.fault = { $0.method == "PUT" ? .status(403, code: "AccessDenied") : nil }
        do {
            _ = try await createVault(makeStore())
            XCTFail("must fail")
        } catch let error as VaultCreator.CreateError {
            guard case .notWritable = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(fake.keys.isEmpty)
    }

    func testDeleteDeniedLeavesOnlyTheTestFile() async throws {
        fake.fault = { $0.method == "DELETE" ? .status(403, code: "AccessDenied") : nil }
        do {
            _ = try await createVault(makeStore())
            XCTFail("must fail")
        } catch let error as VaultCreator.CreateError {
            guard case .notDeletable(let reason, let leftover) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("isn't allowed to delete"), reason)
            XCTAssertEqual(fake.keys, [leftover])
        }
    }

    func testMissingBucketIsExplained() async throws {
        fake.buckets = []
        do {
            _ = try await VaultCreator.probe(store: makeStore(), location: location())
            XCTFail("must fail")
        } catch {
            let text = S3ErrorExplainer.humanReadable(error, bucket: "fake-bucket")
            XCTAssertTrue(text.contains("doesn't exist"), text)
        }
    }

    func testWrongSecretIsExplainedOnUnlock() async throws {
        _ = try await createVault(makeStore())
        fake.fault = { _ in .status(403, code: "SignatureDoesNotMatch") }
        do {
            _ = try await VaultSession.unlock(location: location(), passphrase: VaultRoundTrip.password, store: makeStore())
            XCTFail("must fail")
        } catch {
            let text = S3ErrorExplainer.humanReadable(error, bucket: "fake-bucket")
            XCTAssertTrue(text.contains("secret key doesn't match"), text)
        }
    }

    // MARK: Truncation / partial writes (fail closed)

    func testTruncatedCiphertextNeverYieldsPartialCleartext() async throws {
        let store = makeStore()
        let session = try await createVault(store)
        let file = scratch.appendingPathComponent("a.bin")
        try Data(repeating: 7, count: 100_000).write(to: file)
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "a.bin", contentsURL: file)
        let contentKey = try XCTUnwrap(fake.keys.first { $0.hasSuffix(".c9r") && !$0.hasSuffix("dirid.c9r") })
        fake.fault = { $0.method == "GET" && $0.key == contentKey ? .truncate(40_000) : nil }
        do {
            let data = try await session.cat(cleartextPath: "/a.bin")
            XCTFail("truncated ciphertext must not decrypt (got \(data.count) bytes)")
        } catch {}
    }

    func testTruncatedMasterkeyFailsUnlock() async throws {
        _ = try await createVault(makeStore())
        fake.fault = { $0.method == "GET" && $0.key.hasSuffix("masterkey.cryptomator") ? .truncate(30) : nil }
        do {
            _ = try await VaultSession.unlock(location: location(), passphrase: VaultRoundTrip.password, store: makeStore())
            XCTFail("must fail")
        } catch {}
    }

    func testTruncatedListingFailsClosed() async throws {
        for i in 0..<3 { fake.setObject(Data([1]), key: "p/o\(i)") }
        fake.fault = { $0.query["list-type"] == "2" ? .truncate(120) : nil }
        do {
            _ = try await makeStore().listImmediate(prefix: "p/")
            XCTFail("a cut-off listing must not look like a short folder")
        } catch {}
    }

    func testFailedUploadIsNotListed() async throws {
        let store = makeStore()
        let session = try await createVault(store)
        fake.fault = { $0.method == "PUT" ? .status(500, code: "InternalError") : nil }
        let file = scratch.appendingPathComponent("b.txt")
        try Data("b".utf8).write(to: file)
        do {
            _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "b.txt", contentsURL: file)
            XCTFail("must fail")
        } catch {}
        fake.fault = nil
        let v1 = try await session.list(dirId: "").isEmpty
        XCTAssertTrue(v1)
    }

    func testInterruptedFolderCreateCanBeRetried() async throws {
        let store = makeStore()
        let session = try await createVault(store)
        let before = Set(fake.keys)
        // Let dir.c9r land, fail the new directory's dirid.c9r marker.
        fake.fault = { req in
            req.method == "PUT" && req.key.hasSuffix("dirid.c9r") && !before.contains(req.key) ? .status(500, code: "InternalError") : nil
        }
        do {
            _ = try await session.createDirectory(parentDirId: "", cleartextName: "Half")
            XCTFail("must report failure")
        } catch {}
        fake.fault = nil
        // Retrying must end with a usable folder (or a clear "already exists"), never a crash.
        do {
            let node = try await session.createDirectory(parentDirId: "", cleartextName: "Half")
            XCTAssertEqual(node.cleartextName, "Half")
        } catch VaultError.alreadyExists {
            // Documented gap: a half-written folder blocks re-creation (see review notes).
        }
    }
}
