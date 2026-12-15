import CryptoMakoS3
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Conditional writes, multipart, copy and conflict/unpadded scenarios against FakeS3,
/// plus the server quirks (ignored or rejected conditional headers, no CopyObject).
final class FakeS3WriteTests: XCTestCase {
    private var scratch: URL!
    private let fake = FakeS3.shared

    override func setUpWithError() throws {
        fake.reset()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-fw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        fake.reset()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeStore(threshold: Int64 = S3ObjectStore.defaultMultipartThreshold, part: Int64 = S3ObjectStore.defaultMultipartPartSize,
                           endpoint: String = "http://fake-s3.invalid", injectSession: Bool = true) -> S3ObjectStore {
        S3ObjectStore(
            settings: S3Settings(endpoint: URL(string: endpoint)!, region: "us-east-1", bucket: "fake-bucket",
                                 accessKey: "AKIAFAKE", secretKey: "fake-secret", pathStyle: true),
            session: injectSession ? FakeS3.session() : nil,
            putRetry: PutRetryPolicy(maxAttempts: 3, baseDelay: 0, maxDelay: 0),
            multipartThreshold: threshold,
            multipartPartSize: part
        )
    }

    private var location: VaultLocation {
        VaultLocation(endpoint: URL(string: "http://fake-s3.invalid")!, region: "us-east-1", bucket: "fake-bucket", prefix: "vault/", accessKey: "AKIAFAKE")
    }

    func testConditionalPuts() async throws {
        try await WriteScenarios.conditionalPuts(makeStore(), prefix: "t/")
    }

    func testServerThatIgnoresConditionsIsCoveredByHeadCompare() async throws {
        fake.ignoresConditionalHeaders = true
        try await WriteScenarios.conditionalPuts(makeStore(), prefix: "t/")
    }

    func testServerThatRejectsConditionalHeadersStillWrites() async throws {
        let store = makeStore()
        let tag = try await store.putObject(key: "r/obj", data: Data("a".utf8), condition: .none)
        fake.rejectsConditionalHeaders = true
        _ = try await store.putObject(key: "r/new", data: Data("b".utf8), condition: .ifNoneMatch)
        _ = try await store.putObject(key: "r/obj", data: Data("c".utf8), condition: .ifMatch(tag ?? ""))
        XCTAssertEqual(fake.object("r/obj"), Data("c".utf8))
        XCTAssertEqual(fake.object("r/new"), Data("b".utf8))
        // HEAD-compare still refuses a stale write.
        await WriteScenarios.expectPrecondition {
            _ = try await store.putObject(key: "r/obj", data: Data("d".utf8), condition: .ifMatch(tag ?? ""))
        }
    }

    func testMultipartUploadReassemblesAndHonorsConditions() async throws {
        try await WriteScenarios.multipart(makeStore(threshold: 1000, part: 400), prefix: "t/", size: 2_500, scratch: scratch)
        XCTAssertEqual(fake.completedUploads, 2)
        XCTAssertEqual(fake.openUploads, 0)
    }

    func testMultipartRetriesAPartAndAbortsOnFatalError() async throws {
        let store = makeStore(threshold: 1000, part: 400)
        let url = scratch.appendingPathComponent("f")
        try Data(repeating: 1, count: 1_700).write(to: url)
        fake.fault = { req in
            req.method == "PUT" && req.query["partNumber"] == "2" && req.attempt == 1 ? .status(503, code: "SlowDown") : nil
        }
        _ = try await store.putObject(key: "m/retry", from: url, condition: .none)
        XCTAssertEqual(fake.object("m/retry"), Data(repeating: 1, count: 1_700))

        fake.fault = { req in req.method == "PUT" && req.query["partNumber"] == "3" ? .status(403, code: "AccessDenied") : nil }
        do {
            _ = try await store.putObject(key: "m/fatal", from: url, condition: .none)
            XCTFail("expected failure")
        } catch {}
        XCTAssertNil(fake.object("m/fatal"))
        XCTAssertEqual(fake.openUploads, 0, "parts were aborted, nothing billable left")
        XCTAssertEqual(fake.abortedUploads, 1)
    }

    func testServerSideCopyAndFallback() async throws {
        let store = makeStore()
        try await WriteScenarios.copy(store, prefix: "t/")
        XCTAssertEqual(fake.count("GET"), 1, "server-side copy: only the test's own read downloads")
        fake.copyUnsupported = true
        try await store.copyObject(from: "t/cp/dest", to: "t/cp/fallback", condition: .none)
        XCTAssertEqual(fake.object("t/cp/fallback"), Data("payload".utf8))
        XCTAssertGreaterThan(fake.count("GET"), 1, "fallback downloads and re-uploads")
    }

    func testVaultConflictsAndUnpaddedNames() async throws {
        try await WriteScenarios.vaultConflictsAndUnpaddedNames(makeStore(), location: location, scratch: scratch)
    }

    func testVaultConflictsOnServerIgnoringConditions() async throws {
        fake.ignoresConditionalHeaders = true
        try await WriteScenarios.vaultConflictsAndUnpaddedNames(makeStore(), location: location, scratch: scratch)
    }

    func testInsecureEndpointFailsPerRequestInsteadOfCrashing() async throws {
        let store = makeStore(endpoint: "http://example.invalid", injectSession: false)
        do {
            _ = try await store.getObject(key: "x")
            XCTFail("http:// must be refused")
        } catch ObjectStoreError.transport(let message) {
            XCTAssertTrue(message.contains("https://"), message)
        }
    }
}
