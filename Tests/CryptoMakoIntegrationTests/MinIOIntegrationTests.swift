import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Opt-in: real S3-compatible server (local MinIO). Skipped unless
/// CRYPTOMAKO_S3_IT_ENDPOINT/_BUCKET/_ACCESS_KEY/_SECRET_KEY are set
/// (scripts/minio-test.sh start && source build/minio-test.env).
/// http:// endpoints work only because DEBUG test builds allow an injected session.
final class MinIOIntegrationTests: XCTestCase {
    private struct Env {
        let endpoint: URL
        let bucket: String
        let accessKey: String
        let secretKey: String
    }

    private var env: Env!
    private var prefix = ""
    private var scratch: URL!

    override func setUpWithError() throws {
        let e = ProcessInfo.processInfo.environment
        guard let raw = e["CRYPTOMAKO_S3_IT_ENDPOINT"], let url = URL(string: raw),
              let bucket = e["CRYPTOMAKO_S3_IT_BUCKET"], let ak = e["CRYPTOMAKO_S3_IT_ACCESS_KEY"],
              let sk = e["CRYPTOMAKO_S3_IT_SECRET_KEY"]
        else {
            throw XCTSkip("S3 integration server not configured (scripts/minio-test.sh start; source build/minio-test.env)")
        }
        env = Env(endpoint: url, bucket: bucket, accessKey: ak, secretKey: sk)
        prefix = "it-\(UUID().uuidString.lowercased())/"
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-minio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let env {
            let store = makeStore(secret: env.secretKey)
            for key in (try? await VaultRoundTrip.allKeys(store, prefix: prefix)) ?? [] {
                try? await store.deleteObject(key: key)
            }
        }
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func makeStore(accessKey: String? = nil, secret: String, bucket: String? = nil) -> S3ObjectStore {
        S3ObjectStore(
            settings: S3Settings(
                endpoint: env.endpoint,
                region: "us-east-1",
                bucket: bucket ?? env.bucket,
                accessKey: accessKey ?? env.accessKey,
                secretKey: secret,
                pathStyle: true
            ),
            session: URLSession(configuration: .ephemeral),
            putRetry: PutRetryPolicy(maxAttempts: 2, baseDelay: 0, maxDelay: 0)
        )
    }

    private func location(bucket: String? = nil) -> VaultLocation {
        VaultLocation(endpoint: env.endpoint, region: "us-east-1", bucket: bucket ?? env.bucket, prefix: prefix, accessKey: env.accessKey)
    }

    func testFullRoundTripAgainstMinIO() async throws {
        try await VaultRoundTrip.run(store: makeStore(secret: env.secretKey), location: location(), scratch: scratch)
    }

    func testEmptyPrefixProbesAsEmpty() async throws {
        let probe = try await VaultCreator.probe(store: makeStore(secret: env.secretKey), location: location())
        XCTAssertEqual(probe, .empty)
    }

    func testRealServerErrorsAreExplained() async throws {
        func explain(_ store: S3ObjectStore, bucket: String? = nil) async -> String {
            do {
                _ = try await VaultCreator.probe(store: store, location: location(bucket: bucket))
                return "no error"
            } catch {
                return S3ErrorExplainer.humanReadable(error, bucket: bucket ?? env.bucket)
            }
        }
        let wrongSecret = await explain(makeStore(secret: "definitely-wrong-secret"))
        XCTAssertTrue(wrongSecret.contains("secret key doesn't match") || wrongSecret.contains("isn't allowed to read"), wrongSecret)
        let unknownKey = await explain(makeStore(accessKey: "NOSUCHKEY123", secret: env.secretKey))
        XCTAssertTrue(unknownKey.contains("doesn't recognize this access key") || unknownKey.contains("isn't allowed to read"), unknownKey)
        let missing = await explain(makeStore(secret: env.secretKey, bucket: "no-such-bucket-cm"), bucket: "no-such-bucket-cm")
        XCTAssertTrue(missing.contains("doesn't exist"), missing)
    }

    // MARK: Write path (conditional writes, multipart, copy, conflicts, unpadded names)

    func testConditionalPutsAgainstMinIO() async throws {
        try await WriteScenarios.conditionalPuts(makeStore(secret: env.secretKey), prefix: prefix)
    }

    func testMultipartAgainstMinIO() async throws {
        // S3 requires parts of at least 5 MiB except the last.
        let store = S3ObjectStore(
            settings: S3Settings(endpoint: env.endpoint, region: "us-east-1", bucket: env.bucket,
                                 accessKey: env.accessKey, secretKey: env.secretKey, pathStyle: true),
            session: URLSession(configuration: .ephemeral),
            putRetry: PutRetryPolicy(maxAttempts: 2, baseDelay: 0, maxDelay: 0),
            multipartThreshold: 5 * 1024 * 1024,
            multipartPartSize: 5 * 1024 * 1024
        )
        try await WriteScenarios.multipart(store, prefix: prefix, size: 11 * 1024 * 1024 + 123, scratch: scratch)
    }

    func testServerSideCopyAgainstMinIO() async throws {
        try await WriteScenarios.copy(makeStore(secret: env.secretKey), prefix: prefix)
    }

    func testVaultConflictsAndUnpaddedNamesAgainstMinIO() async throws {
        try await WriteScenarios.vaultConflictsAndUnpaddedNames(makeStore(secret: env.secretKey), location: location(), scratch: scratch)
    }
}
