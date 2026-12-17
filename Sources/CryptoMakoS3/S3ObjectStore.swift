import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(OSLog)
import OSLog
#endif

public struct S3Settings: Sendable {
    public var endpoint: URL
    public var region: String
    public var bucket: String
    public var accessKey: String
    public var secretKey: String
    public var pathStyle: Bool

    public init(
        endpoint: URL,
        region: String,
        bucket: String,
        accessKey: String,
        secretKey: String,
        pathStyle: Bool = true
    ) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.pathStyle = pathStyle
    }
}

/// S3 client built on `URLSession` + hand-rolled SigV4.
///
/// Deliberately free of SwiftNIO: a File Provider extension is memory-capped and
/// cannot afford an event-loop group, and `fetchContents` wants downloads written
/// straight to a file URL.
/// PUT retry budget for transient failures (Mac PR #48 parity, plus HTTP 5xx).
public struct PutRetryPolicy: Sendable, Equatable {
    /// Total attempts including the first one.
    public var maxAttempts: Int
    /// Backoff before retry n is `baseDelay * 2^(n-1)`, capped at `maxDelay`, plus up to 25% jitter.
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval

    public init(maxAttempts: Int = 5, baseDelay: TimeInterval = 0.4, maxDelay: TimeInterval = 5) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelay = max(0, baseDelay)
        self.maxDelay = max(0, maxDelay)
    }

    public static let `default` = PutRetryPolicy()

    /// Delay (seconds) before the retry that follows failed attempt `attempt` (1-based).
    public func backoff(afterAttempt attempt: Int, jitterUnit: Double = Double.random(in: 0..<1)) -> TimeInterval {
        let base = baseDelay * pow(2.0, Double(max(0, attempt - 1)))
        let capped = min(base, maxDelay)
        return capped + capped * 0.25 * min(max(jitterUnit, 0), 1)
    }

    /// URLError / POSIX codes that usually clear on a fresh TCP connection.
    /// Walks `NSUnderlyingErrorKey`. Cancellation and TLS/trust failures are NOT transient.
    public static func isTransientNetworkError(_ error: Error) -> Bool {
        var current: Error? = error
        var depth = 0
        while let err = current, depth < 6 {
            let ns = err as NSError
            if ns.domain == NSURLErrorDomain {
                switch ns.code {
                case NSURLErrorNetworkConnectionLost, // -1005 (WireGuard mid-PUT drop)
                     NSURLErrorTimedOut, // -1001
                     NSURLErrorNotConnectedToInternet, // -1009
                     NSURLErrorCannotConnectToHost: // -1004
                    return true
                default:
                    break
                }
            }
            if ns.domain == NSPOSIXErrorDomain {
                if ns.code == Int(ECONNABORTED) || ns.code == Int(ECONNRESET)
                    || ns.code == Int(ETIMEDOUT) || ns.code == Int(EPIPE)
                {
                    return true
                }
            }
            current = ns.userInfo[NSUnderlyingErrorKey] as? Error
            depth += 1
        }
        return false
    }

    /// HTTP statuses worth retrying for a PUT: server-side 5xx only (MinIO SlowDown is 503).
    public static func isRetryableHTTPStatus(_ status: Int) -> Bool {
        (500...599).contains(status)
    }
}

/// Lock-protected mutable state only (sessionPick), so sharing across tasks is safe.
public final class S3ObjectStore: ObjectStore, @unchecked Sendable {
    /// `true` only in DEBUG builds: injected test sessions may talk to http://.
    #if DEBUG
    public static let allowsInsecureInjectedSession = true
    #else
    public static let allowsInsecureInjectedSession = false
    #endif

    /// Endpoint scheme policy. `https` is always allowed; `http` only for an
    /// injected session and only when `allowInsecureInjected` (DEBUG) is set.
    public static func isEndpointAllowed(
        _ endpoint: URL,
        sessionInjected: Bool,
        allowInsecureInjected: Bool = allowsInsecureInjectedSession
    ) -> Bool {
        let scheme = endpoint.scheme?.lowercased() ?? ""
        if scheme == "https" { return true }
        return scheme == "http" && sessionInjected && allowInsecureInjected
    }

    private let settings: S3Settings
    private let putRetry: PutRetryPolicy
    /// Pool of URLSessions. CFNetwork HTTP/2 multiplexes an entire session onto
    /// one TCP connection per host; Zscaler-style middleboxes often rate-limit
    /// that single flow to ~1 Mbps. Separate sessions → separate TCP connections
    /// so Backup Sync concurrency can actually fill the uplink.
    private let sessions: [URLSession]
    private let sessionPickLock = NSLock()
    private var sessionPick: Int = 0
    /// Set when the endpoint is not allowed (e.g. http:// in a release build). Every
    /// request then fails closed with this message instead of crashing the app.
    private let endpointProblem: String?
    /// Files at least this large upload as S3 multipart (each part retried on its own).
    public let multipartThreshold: Int64
    public let multipartPartSize: Int64

    public static let defaultMultipartThreshold: Int64 = 64 * 1024 * 1024
    public static let defaultMultipartPartSize: Int64 = 16 * 1024 * 1024

    /// - Parameter configureSession: Optional mutator for each pooled
    ///   `URLSessionConfiguration` (e.g. apply app-group proxy preferences).
    ///   Invoked before the session is created; not used when `session` is injected.
    public init(
        settings: S3Settings,
        session: URLSession? = nil,
        putRetry: PutRetryPolicy = .default,
        multipartThreshold: Int64 = S3ObjectStore.defaultMultipartThreshold,
        multipartPartSize: Int64 = S3ObjectStore.defaultMultipartPartSize,
        configureSession: ((URLSessionConfiguration) -> Void)? = nil
    ) {
        self.putRetry = putRetry
        self.multipartThreshold = max(multipartThreshold, 1)
        self.multipartPartSize = max(multipartPartSize, 1)
        // Product policy: HTTPS/ATS only. The http:// exception for injected
        // sessions (unit tests with MockURLProtocol) exists only in DEBUG builds;
        // release builds always require https://.
        self.endpointProblem = Self.isEndpointAllowed(settings.endpoint, sessionInjected: session != nil)
            ? nil
            : "The endpoint URL must start with https:// (got \(settings.endpoint.scheme ?? "no scheme")://)."
        self.settings = settings
        if let session {
            self.sessions = [session]
        } else {
            // MinIO GETs must never hit URLCache: a stale masterkey.cryptomator
            // from before a vault rewrite makes unlock fail while boto/fresh
            // sessions succeed.
            func makeConfig() -> URLSessionConfiguration {
                let config = URLSessionConfiguration.ephemeral
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                config.urlCache = nil
                // Per-session cap; pool size multiplies total connections under HTTP/2.
                config.httpMaximumConnectionsPerHost = 8
                config.httpShouldUsePipelining = true
                // Idle timeout between packets, not a total limit: 2 min of silence means the
                // connection is gone. Large files are multipart, so one part retries, not the file.
                config.timeoutIntervalForRequest = 120
                config.timeoutIntervalForResource = 86_400
                configureSession?(config)
                return config
            }
            // 16 sessions × 8 conn/host ≈ plenty of parallel TCP flows through a
            // middlebox that throttles per connection.
            self.sessions = (0..<16).map { _ in URLSession(configuration: makeConfig()) }
        }
    }

    private func nextSession() -> URLSession {
        sessionPickLock.lock()
        defer { sessionPickLock.unlock() }
        let s = sessions[sessionPick % sessions.count]
        sessionPick &+= 1
        return s
    }

    /// Kept for symmetry with the previous NIO-backed client; `URLSession` needs no teardown.
    public func shutdown() async throws {}

    public func getObject(key: String) async throws -> Data {
        let request = try signedRequest(method: "GET", key: key, query: [])
        let (data, response) = try await send(request, key: key)
        try check(response, key: key, body: data, method: "GET")
        return data
    }

    public func headObject(key: String) async throws -> ListedObject {
        let request = try signedRequest(method: "HEAD", key: key, query: [])
        let (_, response) = try await send(request, key: key)
        try check(response, key: key, body: nil, method: "HEAD")
        guard let http = response as? HTTPURLResponse else {
            throw ObjectStoreError.transport("HEAD returned a non-HTTP response")
        }
        let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? 0
        let eTag = http.value(forHTTPHeaderField: "ETag")?
            .replacingOccurrences(of: "\"", with: "")
        return ListedObject(key: key, size: length, eTag: eTag)
    }

    public func getObject(key: String, to fileURL: URL) async throws {
        let request = try signedRequest(method: "GET", key: key, query: [])
        let (tempURL, response): (URL, URLResponse)
        do {
            (tempURL, response) = try await nextSession().download(for: request)
        } catch {
            throw ObjectStoreError.transport(describe(error))
        }
        do {
            try check(response, key: key, body: nil, method: "GET")
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: fileURL)
    }

    public func listImmediate(prefix: String) async throws -> PrefixListing {
        var objects: [ListedObject] = []
        var prefixes: [String] = []
        var token: String?

        repeat {
            var query = [
                URLQueryItem(name: "list-type", value: "2"),
                URLQueryItem(name: "delimiter", value: "/"),
                URLQueryItem(name: "max-keys", value: "1000"),
                URLQueryItem(name: "prefix", value: prefix),
            ]
            if let token {
                query.append(URLQueryItem(name: "continuation-token", value: token))
            }
            let request = try signedRequest(method: "GET", key: "", query: query)
            let (data, response) = try await send(request, key: prefix)
            try check(response, key: prefix, body: data, method: "GET")

            let result = try ListObjectsParser.parse(data)
            objects.append(contentsOf: result.listing.objects)
            prefixes.append(contentsOf: result.listing.commonPrefixes)
            token = result.isTruncated ? result.nextContinuationToken : nil
        } while token != nil

        return PrefixListing(objects: objects, commonPrefixes: prefixes)
    }


    /// Internal marker: a PUT attempt got a retryable HTTP status (5xx).
    private struct RetryableHTTPStatus: Error {
        let status: Int
        /// Retry right away without spending the retry budget (e.g. resend without
        /// a conditional header the server rejected).
        var immediate = false
    }

    #if canImport(OSLog)
    private static let putLog = Logger(subsystem: "net.gschimmel.cryptomako.ios", category: "s3-put")
    #endif

    /// Runs one PUT attempt at a time. Retries transient network drops and HTTP 5xx with
    /// exponential backoff + jitter. Never retries auth (401/403 → `.accessDenied`),
    /// 404, other 4xx, TLS or cancellation — those fail closed immediately.
    /// After the budget is spent, transient failures surface as `.unavailable`.
    private func withPutRetry(key: String, attemptOnce: () async throws -> Void) async throws {
        var attempt = 0
        while true {
            attempt += 1
            try Task.checkCancellation()
            do {
                try await attemptOnce()
                #if canImport(OSLog)
                if attempt > 1 {
                    Self.putLog.info("S3 PUT succeeded after retry key=\(key, privacy: .private) attempts=\(attempt)")
                }
                #endif
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let http as RetryableHTTPStatus where http.immediate {
                attempt -= 1
                continue
            } catch let store as ObjectStoreError {
                // Already mapped by `check` (403/404/4xx) — fail closed, no retry.
                throw store
            } catch {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                    throw CancellationError()
                }
                let detail: String
                let transient: Bool
                if let http = error as? RetryableHTTPStatus {
                    detail = "HTTP \(http.status) for \(key)"
                    transient = true
                } else {
                    detail = describe(error)
                    transient = PutRetryPolicy.isTransientNetworkError(error)
                }
                guard transient else {
                    throw ObjectStoreError.transport(detail)
                }
                guard attempt < putRetry.maxAttempts else {
                    throw ObjectStoreError.unavailable(
                        "\(detail) (gave up after \(attempt) attempts)"
                    )
                }
                let delay = putRetry.backoff(afterAttempt: attempt)
                #if canImport(OSLog)
                Self.putLog.warning(
                    "S3 PUT transient failure key=\(key, privacy: .private) attempt=\(attempt)/\(self.putRetry.maxAttempts) error=\(detail, privacy: .private) backoffMs=\(Int(delay * 1000))"
                )
                #endif
                if delay > 0 {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }
    }

    /// `check` for PUT attempts: 5xx is surfaced as retryable instead of a hard transport error.
    private func checkPut(_ response: URLResponse, key: String, body: Data?) throws {
        if let http = response as? HTTPURLResponse, PutRetryPolicy.isRetryableHTTPStatus(http.statusCode) {
            throw RetryableHTTPStatus(status: http.statusCode)
        }
        try check(response, key: key, body: body, method: "PUT")
    }

    public func putObject(key: String, data: Data) async throws {
        _ = try await putObject(key: key, data: data, condition: .none)
    }

    public func putObject(key: String, from fileURL: URL) async throws {
        _ = try await putObject(key: key, from: fileURL, condition: .none)
    }

    /// Conditional headers for a write. Servers that ignore them are covered by the
    /// HEAD-compare in verify(_:key:) that runs first.
    private static func conditionHeaders(_ condition: WriteCondition) -> [String: String] {
        switch condition {
        case .none: return [:]
        case .ifNoneMatch: return ["If-None-Match": "*"]
        case .ifMatch(let eTag): return ["If-Match": "\"\(WriteCondition.normalize(eTag))\""]
        }
    }

    /// True when the server rejected the conditional header itself (old MinIO, some
    /// S3-compatibles): retry once without it, since the HEAD-compare already passed.
    private static func rejectsConditionalHeader(_ response: URLResponse, body: Data?) -> Bool {
        guard let http = response as? HTTPURLResponse else { return false }
        if http.statusCode == 501 { return true }
        guard http.statusCode == 400, let code = body.flatMap(S3ErrorBody.parse)?.code else { return false }
        return code == "NotImplemented" || code == "InvalidArgument"
    }

    private static func eTag(of response: URLResponse) -> String? {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag").map(WriteCondition.normalize)
    }

    public func putObject(key: String, data: Data, condition: WriteCondition) async throws -> String? {
        try await verify(condition, key: key)
        // Hash the body so MinIO/S3 accept the SigV4 signature. Success means
        // the remote object exists — never treat a local CloudStorage write as done.
        let digest = SHA256.hash(data: data)
        let payloadHash = digest.map { String(format: "%02x", $0) }.joined()
        var headers = Self.conditionHeaders(condition)
        var eTag: String?
        try await withPutRetry(key: key) {
            // Re-sign every attempt (fresh x-amz-date) and pick a fresh pooled session
            // so a retry rides a new TCP flow.
            var request = try self.signedRequest(method: "PUT", key: key, query: [], payloadHash: payloadHash)
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            request.httpBody = data
            request.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
            let (body, response) = try await self.nextSession().data(for: request)
            if !headers.isEmpty, Self.rejectsConditionalHeader(response, body: body) {
                headers = [:]
                throw RetryableHTTPStatus(status: 0, immediate: true)
            }
            try self.checkPut(response, key: key, body: body)
            eTag = Self.eTag(of: response)
        }
        // PUT HTTP 2xx is durable success. No follow-up HEAD (it doubled RTT per object).
        return eTag
    }

    /// Stream ciphertext from disk with UNSIGNED-PAYLOAD (no full-file RAM + SHA256).
    /// Large files go multipart so a dropped connection costs one part, not the file.
    public func putObject(key: String, from fileURL: URL, condition: WriteCondition) async throws -> String? {
        let size = Int64((try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try await verify(condition, key: key)
        if size >= multipartThreshold {
            return try await multipartUpload(key: key, fileURL: fileURL, size: size, condition: condition)
        }
        var headers = Self.conditionHeaders(condition)
        var eTag: String?
        try await withPutRetry(key: key) {
            var request = try self.signedRequest(
                method: "PUT",
                key: key,
                query: [],
                payloadHash: "UNSIGNED-PAYLOAD"
            )
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            request.setValue(String(size), forHTTPHeaderField: "Content-Length")
            let (body, response) = try await self.nextSession().upload(for: request, fromFile: fileURL)
            if !headers.isEmpty, Self.rejectsConditionalHeader(response, body: body) {
                headers = [:]
                throw RetryableHTTPStatus(status: 0, immediate: true)
            }
            try self.checkPut(response, key: key, body: nil)
            eTag = Self.eTag(of: response)
        }
        return eTag
    }

    // MARK: Multipart

    private func multipartUpload(key: String, fileURL: URL, size: Int64, condition: WriteCondition) async throws -> String? {
        // 1) Create
        var uploadID = ""
        try await withPutRetry(key: key) {
            let request = try self.signedRequest(method: "POST", key: key, query: [URLQueryItem(name: "uploads", value: "")])
            let (body, response) = try await self.nextSession().data(for: request)
            try self.checkPut(response, key: key, body: body)
            guard let id = Self.xmlValue("UploadId", in: body) else {
                throw ObjectStoreError.transport("multipart upload for \(key) returned no UploadId")
            }
            uploadID = id
        }
        do {
            // 2) Parts, one at a time, each with its own retry budget.
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var parts: [(Int, String)] = []
            var offset: Int64 = 0
            var number = 1
            while offset < size {
                try Task.checkCancellation()
                try handle.seek(toOffset: UInt64(offset))
                let chunk = try handle.read(upToCount: Int(min(multipartPartSize, size - offset))) ?? Data()
                guard !chunk.isEmpty else { break }
                let hash = SHA256.hash(data: chunk).map { String(format: "%02x", $0) }.joined()
                let partNumber = number
                var partTag = ""
                try await withPutRetry(key: key) {
                    var request = try self.signedRequest(
                        method: "PUT", key: key,
                        query: [URLQueryItem(name: "partNumber", value: String(partNumber)), URLQueryItem(name: "uploadId", value: uploadID)],
                        payloadHash: hash
                    )
                    request.httpBody = chunk
                    request.setValue(String(chunk.count), forHTTPHeaderField: "Content-Length")
                    let (body, response) = try await self.nextSession().data(for: request)
                    try self.checkPut(response, key: key, body: body)
                    partTag = Self.eTag(of: response) ?? ""
                }
                parts.append((partNumber, partTag))
                offset += Int64(chunk.count)
                number += 1
            }
            // 3) Complete (conditional headers apply to the final object).
            var xml = "<CompleteMultipartUpload>"
            for (n, tag) in parts { xml += "<Part><PartNumber>\(n)</PartNumber><ETag>\"\(tag)\"</ETag></Part>" }
            xml += "</CompleteMultipartUpload>"
            let payload = Data(xml.utf8)
            let payloadHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            var headers = Self.conditionHeaders(condition)
            var eTag: String?
            try await withPutRetry(key: key) {
                var request = try self.signedRequest(method: "POST", key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)], payloadHash: payloadHash)
                for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
                request.httpBody = payload
                request.setValue(String(payload.count), forHTTPHeaderField: "Content-Length")
                let (body, response) = try await self.nextSession().data(for: request)
                if !headers.isEmpty, Self.rejectsConditionalHeader(response, body: body) {
                    headers = [:]
                    throw RetryableHTTPStatus(status: 0, immediate: true)
                }
                try self.checkPut(response, key: key, body: body)
                // S3 can answer 200 with an <Error> document when completion fails late.
                if let code = S3ErrorBody.parse(body)?.code, !code.isEmpty {
                    if code == "PreconditionFailed" { throw ObjectStoreError.preconditionFailed(key) }
                    throw RetryableHTTPStatus(status: 500)
                }
                eTag = Self.xmlValue("ETag", in: body).map(WriteCondition.normalize) ?? Self.eTag(of: response)
            }
            return eTag
        } catch {
            // Never leave billable orphan parts behind.
            if let abort = try? signedRequest(method: "DELETE", key: key, query: [URLQueryItem(name: "uploadId", value: uploadID)]) {
                _ = try? await nextSession().data(for: abort)
            }
            throw error
        }
    }

    private static func xmlValue(_ tag: String, in data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#34;", with: "\"")
    }

    // MARK: Copy

    /// Server-side CopyObject (ciphertext never leaves the bucket). Falls back to
    /// download + upload when the server can't copy (too large / not implemented).
    public func copyObject(from sourceKey: String, to destinationKey: String, condition: WriteCondition) async throws {
        try await verify(condition, key: destinationKey)
        let encodedSource = "/" + settings.bucket + "/" + (sourceKey.addingPercentEncoding(withAllowedCharacters: Self.copySourceAllowed) ?? sourceKey)
        do {
            try await withPutRetry(key: destinationKey) {
                let request = try self.signedRequest(
                    method: "PUT", key: destinationKey, query: [],
                    signedHeaders: ["x-amz-copy-source": encodedSource]
                )
                let (body, response) = try await self.nextSession().data(for: request)
                // No server-side copy here (501 / NotImplemented): fall back below, no retries.
                if let http = response as? HTTPURLResponse,
                   http.statusCode == 501 || (http.statusCode == 400 && S3ErrorBody.parse(body)?.code == "NotImplemented") {
                    throw ObjectStoreError.transport("NotImplemented: CopyObject for \(destinationKey)")
                }
                try self.checkPut(response, key: destinationKey, body: body)
                if let code = S3ErrorBody.parse(body)?.code, !code.isEmpty {
                    throw RetryableHTTPStatus(status: 500)
                }
            }
        } catch ObjectStoreError.transport(let message) where message.contains("NotImplemented") || message.contains("EntityTooLarge") || message.contains("InvalidRequest") {
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("cryptomako-copy-\(UUID().uuidString).c9r")
            defer { try? FileManager.default.removeItem(at: temp) }
            try await getObject(key: sourceKey, to: temp)
            _ = try await putObject(key: destinationKey, from: temp, condition: condition)
        }
    }

    private static let copySourceAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~/")
        return set
    }()

    public func deleteObject(key: String) async throws {
        let request = try signedRequest(method: "DELETE", key: key, query: [])
        let (body, response) = try await send(request, key: key)
        try check(response, key: key, body: body, method: "DELETE")
    }

    // MARK: - Request building

    private func signedRequest(method: String, key: String, query: [URLQueryItem], payloadHash: String = SigV4.emptyPayloadSHA256, signedHeaders: [String: String] = [:]) throws -> URLRequest {
        if let endpointProblem {
            throw ObjectStoreError.transport(endpointProblem)
        }
        guard var components = URLComponents(url: settings.endpoint, resolvingAgainstBaseURL: false) else {
            throw ObjectStoreError.transport("bad endpoint")
        }
        if settings.pathStyle {
            components.path = "/" + settings.bucket + (key.isEmpty ? "/" : "/" + key)
        } else {
            guard let host = components.host else {
                throw ObjectStoreError.transport("bad endpoint host")
            }
            components.host = settings.bucket + "." + host
            components.path = key.isEmpty ? "/" : "/" + key
        }
        components.percentEncodedQuery = query.isEmpty
            ? nil
            : SigV4.canonicalQueryString(items: query)

        guard let url = components.url else {
            throw ObjectStoreError.transport("bad request URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let headers = SigV4.sign(
            request: request,
            credentials: SigV4.Credentials(
                accessKey: settings.accessKey,
                secretKey: settings.secretKey,
                region: settings.region
            ),
            payloadHash: payloadHash,
            extraHeaders: signedHeaders
        )
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    private func send(_ request: URLRequest, key: String) async throws -> (Data, URLResponse) {
        do {
            return try await nextSession().data(for: request)
        } catch {
            throw ObjectStoreError.transport(describe(error))
        }
    }

    /// Errors carry the HTTP method plus the parsed S3 Code/Message (never the raw body,
    /// which may echo request IDs), so `S3ErrorExplainer` can turn them into plain language.
    /// 401/403 stay `accessDenied` (fail closed, never retried).
    private func check(_ response: URLResponse, key: String, body: Data?, method: String = "GET") throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200...299:
            return
        case 404:
            // A missing bucket is a configuration error, not a missing object.
            guard body.flatMap(S3ErrorBody.parse)?.code == "NoSuchBucket" else {
                throw ObjectStoreError.notFound(key)
            }
            throw ObjectStoreError.transport("HTTP 404 for \(key) (\(method))\(Self.errorDetail(body))")
        case 412:
            throw ObjectStoreError.preconditionFailed(key)
        case 409 where body.flatMap(S3ErrorBody.parse)?.code == "ConditionalRequestConflict":
            throw ObjectStoreError.preconditionFailed(key)
        case 401, 403:
            // Auth / SigV4 signature / clock skew. Fail closed; never retried.
            throw ObjectStoreError.accessDenied("access denied for \(key) (HTTP \(http.statusCode), \(method))\(Self.errorDetail(body))")
        default:
            throw ObjectStoreError.transport("HTTP \(http.statusCode) for \(key) (\(method))\(Self.errorDetail(body))")
        }
    }

    /// " Code: Message" from an S3 error document; empty for anything else.
    static func errorDetail(_ body: Data?) -> String {
        guard let body, !body.isEmpty, let parsed = S3ErrorBody.parse(body) else { return "" }
        let summary = parsed.summary
            .components(separatedBy: .newlines).joined(separator: " ")
        return summary.isEmpty ? "" : " " + String(summary.prefix(300))
    }

    /// Never interpolate the request: it carries the Authorization header.
    private func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }
}
