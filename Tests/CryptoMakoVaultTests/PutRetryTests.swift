import CryptoMakoS3
import CryptoMakoShared
import CryptoMakoVault
import XCTest

/// PUT retry (Mac PR #48 parity + 5xx) and per-file failure isolation.
final class PutRetryTests: XCTestCase {
    private var store: S3ObjectStore!
    private let lock = NSLock()
    private var calls = 0

    override func setUp() {
        super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        store = S3ObjectStore(
            settings: S3Settings(
                endpoint: URL(string: "http://127.0.0.1:9000")!,
                region: "us-east-1",
                bucket: "cryptomako-poc",
                accessKey: "cryptomako",
                secretKey: "cryptomako-minio-dev",
                pathStyle: true
            ),
            session: URLSession(configuration: config),
            putRetry: PutRetryPolicy(maxAttempts: 4, baseDelay: 0.001, maxDelay: 0.005)
        )
        calls = 0
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    private func bumpCalls() -> Int {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return calls
    }

    private func callCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    private func respond(_ request: URLRequest, _ status: Int) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
    }

    private func tempFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cm-put-\(UUID().uuidString)")
        try Data("ciphertext".utf8).write(to: url)
        return url
    }

    // MARK: S3ObjectStore

    func testDataPutRetriesNetworkConnectionLostThenSucceeds() async throws {
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            if self.bumpCalls() < 3 { throw URLError(.networkConnectionLost) }
            return self.respond(request, 200)
        }
        try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
        XCTAssertEqual(callCount(), 3)
    }

    func testDataPutRetries503ThenSucceeds() async throws {
        MockURLProtocol.handler = { request in
            self.bumpCalls() < 2 ? self.respond(request, 503) : self.respond(request, 200)
        }
        try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
        XCTAssertEqual(callCount(), 2)
    }

    func testFilePutRetries500AndTimeoutThenSucceeds() async throws {
        let file = try tempFile()
        defer { try? FileManager.default.removeItem(at: file) }
        MockURLProtocol.handler = { request in
            switch self.bumpCalls() {
            case 1: return self.respond(request, 500)
            case 2: throw URLError(.timedOut)
            default: return self.respond(request, 200)
            }
        }
        try await store.putObject(key: "family/y.c9r", from: file)
        XCTAssertEqual(callCount(), 3)
    }

    func testPersistentDropBecomesUnavailableAfterMaxAttempts() async {
        MockURLProtocol.handler = { _ in
            _ = self.bumpCalls()
            throw URLError(.networkConnectionLost)
        }
        do {
            try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
            XCTFail("expected unavailable")
        } catch ObjectStoreError.unavailable {
            XCTAssertEqual(callCount(), 4)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testPersistent502OnFilePutBecomesUnavailable() async throws {
        let file = try tempFile()
        defer { try? FileManager.default.removeItem(at: file) }
        MockURLProtocol.handler = { request in
            _ = self.bumpCalls()
            return self.respond(request, 502)
        }
        do {
            try await store.putObject(key: "family/y.c9r", from: file)
            XCTFail("expected unavailable")
        } catch ObjectStoreError.unavailable(let message) {
            XCTAssertTrue(message.contains("HTTP 502"))
            XCTAssertEqual(callCount(), 4)
        }
    }

    func testAuthFailuresAreNeverRetried() async {
        for status in [401, 403] {
            calls = 0
            MockURLProtocol.handler = { request in
                _ = self.bumpCalls()
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                        Data("SignatureDoesNotMatch".utf8))
            }
            do {
                try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
                XCTFail("expected accessDenied for \(status)")
            } catch let error as ObjectStoreError {
                XCTAssertTrue(error.isAuthFailure, "\(status) → \(error)")
                XCTAssertEqual(callCount(), 1, "HTTP \(status) must not be retried")
            } catch {
                XCTFail("unexpected \(error)")
            }
        }
    }

    func testFilePut403IsNotRetried() async throws {
        let file = try tempFile()
        defer { try? FileManager.default.removeItem(at: file) }
        MockURLProtocol.handler = { request in
            _ = self.bumpCalls()
            return self.respond(request, 403)
        }
        do {
            try await store.putObject(key: "family/y.c9r", from: file)
            XCTFail("expected accessDenied")
        } catch ObjectStoreError.accessDenied {
            XCTAssertEqual(callCount(), 1)
        }
    }

    func testClient4xxAndTLSFailuresAreNotRetried() async {
        MockURLProtocol.handler = { request in
            _ = self.bumpCalls()
            return self.respond(request, 400)
        }
        do {
            try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
            XCTFail("expected transport")
        } catch ObjectStoreError.transport {
            XCTAssertEqual(callCount(), 1)
        } catch {
            XCTFail("unexpected \(error)")
        }

        calls = 0
        MockURLProtocol.handler = { _ in
            _ = self.bumpCalls()
            throw URLError(.serverCertificateUntrusted)
        }
        do {
            try await store.putObject(key: "family/x.c9r", data: Data("hi".utf8))
            XCTFail("expected transport")
        } catch ObjectStoreError.transport {
            XCTAssertEqual(callCount(), 1)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testBackoffIsExponentialCappedWithBoundedJitter() {
        let policy = PutRetryPolicy(maxAttempts: 5, baseDelay: 0.4, maxDelay: 5)
        XCTAssertEqual(policy.backoff(afterAttempt: 1, jitterUnit: 0), 0.4, accuracy: 1e-9)
        XCTAssertEqual(policy.backoff(afterAttempt: 2, jitterUnit: 0), 0.8, accuracy: 1e-9)
        XCTAssertEqual(policy.backoff(afterAttempt: 3, jitterUnit: 0), 1.6, accuracy: 1e-9)
        XCTAssertEqual(policy.backoff(afterAttempt: 10, jitterUnit: 0), 5, accuracy: 1e-9)
        XCTAssertEqual(policy.backoff(afterAttempt: 1, jitterUnit: 1), 0.5, accuracy: 1e-9)
        for _ in 0..<50 {
            let d = policy.backoff(afterAttempt: 2)
            XCTAssertGreaterThanOrEqual(d, 0.8)
            XCTAssertLessThanOrEqual(d, 1.0)
        }
        XCTAssertEqual(PutRetryPolicy.default.maxAttempts, 5)
    }

    func testTransientClassifierWalksUnderlyingErrors() {
        let posixReset = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))
        let wrapped = NSError(domain: "kCFErrorDomainCFNetwork", code: 303, userInfo: [NSUnderlyingErrorKey: posixReset])
        XCTAssertTrue(PutRetryPolicy.isTransientNetworkError(wrapped))
        XCTAssertTrue(PutRetryPolicy.isTransientNetworkError(URLError(.networkConnectionLost)))
        XCTAssertFalse(PutRetryPolicy.isTransientNetworkError(URLError(.cancelled)))
        XCTAssertFalse(PutRetryPolicy.isTransientNetworkError(URLError(.secureConnectionFailed)))
        XCTAssertTrue(PutRetryPolicy.isRetryableHTTPStatus(503))
        XCTAssertFalse(PutRetryPolicy.isRetryableHTTPStatus(403))
        XCTAssertFalse(PutRetryPolicy.isRetryableHTTPStatus(404))
    }

    // MARK: Per-file isolation policy

    func testFailurePolicyIsolatesOnlyTransientAndLocalVanish() {
        typealias P = BackupPutFailurePolicy
        XCTAssertEqual(P.classify(ObjectStoreError.unavailable("x")), .isolate)
        XCTAssertEqual(P.classify(VaultError.store(.unavailable("x"))), .isolate)
        XCTAssertEqual(P.classify(CocoaError(.fileReadNoSuchFile)), .isolate)

        XCTAssertEqual(P.classify(ObjectStoreError.accessDenied("HTTP 403")), .failClosed)
        XCTAssertEqual(P.classify(VaultError.store(.accessDenied("HTTP 401"))), .failClosed)
        XCTAssertEqual(P.classify(ObjectStoreError.transport("TLS")), .failClosed)
        XCTAssertEqual(P.classify(ObjectStoreError.notFound("k")), .failClosed)
        XCTAssertEqual(P.classify(VaultError.missingMasterkey), .failClosed)
        XCTAssertEqual(P.classify(VaultError.unlockFailed), .failClosed)
        XCTAssertEqual(P.classify(VaultError.invalidJWT), .failClosed)
        XCTAssertEqual(P.classify(NSError(domain: "CryptoError", code: 1)), .failClosed)

        XCTAssertEqual(P.classify(CancellationError()), .cancel)
        XCTAssertEqual(P.classify(URLError(.cancelled)), .cancel)
    }

    func testLedgerKeepsGoingAndTripsBreakerOnlyOnConsecutiveFailures() {
        var ledger = BackupPutFailureLedger(consecutiveFailureLimit: 3)
        XCTAssertFalse(ledger.noteFailure(relativePath: "a.jpg", error: ObjectStoreError.unavailable("drop")))
        XCTAssertFalse(ledger.noteFailure(relativePath: "b.jpg", error: ObjectStoreError.unavailable("drop")))
        ledger.noteSuccess()
        XCTAssertFalse(ledger.noteFailure(relativePath: "c.jpg", error: ObjectStoreError.unavailable("drop")))
        XCTAssertEqual(ledger.failures.map(\.relativePath), ["a.jpg", "b.jpg", "c.jpg"])
        XCTAssertTrue(ledger.summary().hasPrefix("3 file(s) failed"))
        XCTAssertFalse(ledger.noteFailure(relativePath: "d.jpg", error: ObjectStoreError.unavailable("drop")))
        XCTAssertTrue(ledger.noteFailure(relativePath: "e.jpg", error: ObjectStoreError.unavailable("drop")))
        XCTAssertTrue(ledger.summary(maxPaths: 2).contains("+3 more"))
    }

    /// Mirrors the runBackup loop: one flaky file is recorded, siblings still upload.
    func testAbsorbIsolatesFlakyFileAndSiblingsContinue() throws {
        var ledger = BackupPutFailureLedger()
        var uploaded: [String] = []
        for name in ["a", "bad", "c", "vanished"] {
            do {
                if name == "bad" { throw ObjectStoreError.unavailable("HTTP 503 (gave up after 5 attempts)") }
                if name == "vanished" { throw CocoaError(.fileReadNoSuchFile) }
                uploaded.append(name)
                ledger.noteSuccess()
            } catch {
                try ledger.absorb(error, relativePath: name)
            }
        }
        XCTAssertEqual(uploaded, ["a", "c"])
        XCTAssertEqual(ledger.failures.map(\.relativePath), ["bad", "vanished"])
    }

    func testAbsorbFailsClosedOnAuthVaultAndCancel() {
        var ledger = BackupPutFailureLedger()
        XCTAssertThrowsError(try ledger.absorb(ObjectStoreError.accessDenied("HTTP 403"), relativePath: "a")) {
            XCTAssertEqual(($0 as? ObjectStoreError)?.isAuthFailure, true)
        }
        XCTAssertThrowsError(try ledger.absorb(VaultError.missingMasterkey, relativePath: "a"))
        XCTAssertThrowsError(try ledger.absorb(URLError(.cancelled), relativePath: "a")) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertTrue(ledger.isEmpty, "fail-closed errors are not recorded as isolated failures")
    }

    func testAbsorbTripsBreakerWhenRemoteLooksDown() throws {
        var ledger = BackupPutFailureLedger(consecutiveFailureLimit: 2)
        try ledger.absorb(ObjectStoreError.unavailable("drop"), relativePath: "a")
        XCTAssertThrowsError(try ledger.absorb(ObjectStoreError.unavailable("drop"), relativePath: "b")) {
            guard case BackupRunError.remoteUnavailable(let n, _)? = $0 as? BackupRunError else {
                return XCTFail("expected breaker, got \($0)")
            }
            XCTAssertEqual(n, 2)
        }
    }

    // MARK: lastFullSyncAt (Mac #44 parity)

    func testLastFullSyncAtIsBackwardCompatibleAndRoundTrips() throws {
        let legacy = Data(#"{"sources":[{"id":"s1","path":"/tmp/a","vaultFolderName":"a","addedAt":0}]}"#.utf8)
        var store = try JSONDecoder().decode(BackupSourcesStore.self, from: legacy)
        XCTAssertNil(store.sources[0].lastFullSyncAt)

        let stamp = Date(timeIntervalSinceReferenceDate: 12_345)
        XCTAssertTrue(store.markFullSync(id: "s1", at: stamp))
        XCTAssertFalse(store.markFullSync(id: "missing", at: stamp))

        let data = try JSONEncoder().encode(store)
        let decoded = try JSONDecoder().decode(BackupSourcesStore.self, from: data)
        XCTAssertEqual(decoded.sources[0].lastFullSyncAt, stamp)
        XCTAssertEqual(decoded.source(matchingPath: "/tmp/a")?.id, "s1")
    }
}
