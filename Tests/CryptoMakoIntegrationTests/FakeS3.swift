import Foundation
import XCTest

/// Faithful-enough in-process S3 (path-style, ListObjectsV2 with delimiter and pagination)
/// behind a URLProtocol, with per-request fault injection. Drives the real
/// `S3ObjectStore` (SigV4, retries, error mapping) without a network.
final class FakeS3: @unchecked Sendable {
    enum Fault {
        /// Respond with this status and an optional S3 `<Error>` code.
        case status(Int, code: String?)
        /// Fail the request like a dropped/timeout connection.
        case urlError(URLError.Code)
        /// Serve only the first `n` bytes of the real body (GET) with a 200.
        case truncate(Int)
    }

    struct Request {
        let method: String
        let bucket: String
        let key: String
        let query: [String: String]
        /// 1 for the first time this (method, key) is seen, 2 for the retry, ...
        let attempt: Int
    }

    static let shared = FakeS3()

    private let lock = NSLock()
    private var objects: [String: Data] = [:]
    private var attempts: [String: Int] = [:]
    private(set) var log: [String] = []
    var buckets: Set<String> = ["fake-bucket"]
    /// Forces small ListObjectsV2 pages to exercise continuation tokens.
    var pageSize = 1000
    var fault: ((Request) -> Fault?)?
    /// Per-object ETags (a new one on every write), like real S3.
    private var etags: [String: String] = [:]
    private var etagCounter = 0
    /// Simulates S3-compatibles that silently ignore If-Match / If-None-Match.
    var ignoresConditionalHeaders = false
    /// Simulates S3-compatibles that answer the conditional header itself with 501.
    var rejectsConditionalHeaders = false
    /// Simulates servers without server-side CopyObject (501 NotImplemented).
    var copyUnsupported = false
    /// Multipart uploads in flight: uploadId -> (key, parts by number).
    private var uploads: [String: (key: String, parts: [Int: Data])] = [:]
    private(set) var abortedUploads = 0
    private(set) var completedUploads = 0

    var openUploads: Int {
        lock.lock(); defer { lock.unlock() }
        return uploads.count
    }

    func eTag(_ key: String, bucket: String = "fake-bucket") -> String? {
        lock.lock(); defer { lock.unlock() }
        return etags["\(bucket)/\(key)"]
    }

    private func store(_ data: Data, at full: String) -> String {
        etagCounter += 1
        let tag = "v\(etagCounter)"
        objects[full] = data
        etags[full] = tag
        return tag
    }

    /// nil when the write may go ahead.
    private func conditionFailure(_ request: URLRequest, full: String) -> (Int, [String: String], Data, URLError.Code?)? {
        let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
        let ifMatch = request.value(forHTTPHeaderField: "If-Match")
        guard ifNoneMatch != nil || ifMatch != nil else { return nil }
        if rejectsConditionalHeaders { return Self.error(501, "NotImplemented") }
        if ignoresConditionalHeaders { return nil }
        if ifNoneMatch == "*", objects[full] != nil { return Self.error(412, "PreconditionFailed") }
        if let ifMatch {
            let want = ifMatch.replacingOccurrences(of: "\"", with: "")
            guard let have = etags[full], have == want else { return Self.error(412, "PreconditionFailed") }
        }
        return nil
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        objects = [:]; attempts = [:]; log = []; buckets = ["fake-bucket"]; pageSize = 1000; fault = nil
        etags = [:]; etagCounter = 0; ignoresConditionalHeaders = false; rejectsConditionalHeaders = false
        copyUnsupported = false; uploads = [:]; abortedUploads = 0; completedUploads = 0
    }

    var keys: [String] {
        lock.lock(); defer { lock.unlock() }
        return objects.keys.map { String($0.split(separator: "/", maxSplits: 1).last ?? "") }.sorted()
    }

    func object(_ key: String, bucket: String = "fake-bucket") -> Data? {
        lock.lock(); defer { lock.unlock() }
        return objects["\(bucket)/\(key)"]
    }

    func setObject(_ data: Data?, key: String, bucket: String = "fake-bucket") {
        lock.lock(); defer { lock.unlock() }
        let full = "\(bucket)/\(key)"
        if let data { _ = store(data, at: full) } else { objects[full] = nil; etags[full] = nil }
    }

    func count(_ method: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return log.filter { $0.hasPrefix(method + " ") }.count
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeS3Protocol.self]
        config.timeoutIntervalForRequest = 5
        return URLSession(configuration: config)
    }

    // MARK: Handling

    fileprivate func handle(_ request: URLRequest, body: Data?) -> (Int, [String: String], Data, URLError.Code?) {
        guard let url = request.url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return (400, [:], Data(), nil)
        }
        var query: [String: String] = [:]
        for item in comps.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let parts = comps.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        let bucket = parts.first.map(String.init) ?? ""
        let key = parts.count > 1 ? String(parts[1]) : ""
        let method = request.httpMethod ?? "GET"

        lock.lock()
        let id = "\(method) \(key)"
        attempts[id, default: 0] += 1
        let attempt = attempts[id]!
        log.append(id)
        let hook = fault
        lock.unlock()

        guard request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 ") == true else {
            return Self.error(403, "AccessDenied")
        }
        var truncateTo: Int?
        if let f = hook?(Request(method: method, bucket: bucket, key: key, query: query, attempt: attempt)) {
            switch f {
            case .status(let code, let s3code): return Self.error(code, s3code)
            case .urlError(let code): return (0, [:], Data(), code)
            case .truncate(let n): truncateTo = n
            }
        }

        lock.lock(); defer { lock.unlock() }
        guard buckets.contains(bucket) else { return Self.error(404, "NoSuchBucket") }
        let full = "\(bucket)/\(key)"
        switch method {
        case "POST" where query["uploads"] != nil:
            let id = "upload-\(UUID().uuidString)"
            uploads[id] = (key, [:])
            let xml = "<InitiateMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>\(Self.esc(key))</Key><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>"
            return (200, ["Content-Type": "application/xml"], Data(xml.utf8), nil)
        case "PUT" where query["uploadId"] != nil:
            guard let id = query["uploadId"], var upload = uploads[id], let n = Int(query["partNumber"] ?? "") else {
                return Self.error(404, "NoSuchUpload")
            }
            upload.parts[n] = body ?? Data()
            uploads[id] = upload
            return (200, ["ETag": "\"part-\(n)\""], Data(), nil)
        case "POST" where query["uploadId"] != nil:
            guard let id = query["uploadId"], let upload = uploads[id] else { return Self.error(404, "NoSuchUpload") }
            if let failure = conditionFailure(request, full: full) { return failure }
            let data = upload.parts.keys.sorted().reduce(into: Data()) { $0.append(upload.parts[$1]!) }
            uploads[id] = nil
            completedUploads += 1
            let tag = store(data, at: full)
            let xml = "<CompleteMultipartUploadResult><Key>\(Self.esc(key))</Key><ETag>&quot;\(tag)&quot;</ETag></CompleteMultipartUploadResult>"
            return (200, ["Content-Type": "application/xml"], Data(xml.utf8), nil)
        case "DELETE" where query["uploadId"] != nil:
            if let id = query["uploadId"], uploads.removeValue(forKey: id) != nil { abortedUploads += 1 }
            return (204, [:], Data(), nil)
        case "PUT" where request.value(forHTTPHeaderField: "x-amz-copy-source") != nil:
            if copyUnsupported { return Self.error(501, "NotImplemented") }
            let raw = request.value(forHTTPHeaderField: "x-amz-copy-source") ?? ""
            let source = (raw.removingPercentEncoding ?? raw).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let data = objects[source] else { return Self.error(404, "NoSuchKey") }
            if let failure = conditionFailure(request, full: full) { return failure }
            let tag = store(data, at: full)
            let xml = "<CopyObjectResult><ETag>&quot;\(tag)&quot;</ETag></CopyObjectResult>"
            return (200, ["Content-Type": "application/xml"], Data(xml.utf8), nil)
        case "PUT":
            if let failure = conditionFailure(request, full: full) { return failure }
            let tag = store(body ?? Data(), at: full)
            return (200, ["ETag": "\"\(tag)\""], Data(), nil)
        case "HEAD":
            guard let data = objects[full] else { return (404, [:], Data(), nil) }
            return (200, ["Content-Length": String(data.count), "ETag": "\"\(etags[full] ?? "etag")\""], Data(), nil)
        case "DELETE":
            objects[full] = nil
            etags[full] = nil
            return (204, [:], Data(), nil)
        case "GET" where key.isEmpty && query["list-type"] == "2":
            var data = list(bucket: bucket, prefix: query["prefix"] ?? "", delimiter: query["delimiter"], token: query["continuation-token"])
            if let n = truncateTo { data = data.prefix(n) }
            return (200, ["Content-Type": "application/xml"], data, nil)
        case "GET":
            guard var data = objects[full] else { return Self.error(404, "NoSuchKey") }
            if let n = truncateTo { data = data.prefix(n) }
            return (200, ["ETag": "\"\(etags[full] ?? "etag")\""], data, nil)
        default:
            return Self.error(405, "MethodNotAllowed")
        }
    }

    private func list(bucket: String, prefix: String, delimiter: String?, token: String?) -> Data {
        var entries: [(String, Bool, Int)] = [] // name, isPrefix, size
        var seen = Set<String>()
        for (full, data) in objects where full.hasPrefix("\(bucket)/") {
            let key = String(full.dropFirst(bucket.count + 1))
            guard key.hasPrefix(prefix) else { continue }
            let rest = key.dropFirst(prefix.count)
            if let delimiter, let r = rest.range(of: delimiter) {
                let p = prefix + rest[..<r.upperBound]
                if seen.insert(p).inserted { entries.append((p, true, 0)) }
            } else {
                entries.append((key, false, data.count))
            }
        }
        entries.sort { $0.0 < $1.0 }
        let start = token.flatMap(Int.init) ?? 0
        let page = Array(entries.dropFirst(start).prefix(pageSize))
        let truncated = start + page.count < entries.count
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Name>\(bucket)</Name><Prefix>\(Self.esc(prefix))</Prefix><KeyCount>\(page.count)</KeyCount><IsTruncated>\(truncated)</IsTruncated>"
        if truncated { xml += "<NextContinuationToken>\(start + page.count)</NextContinuationToken>" }
        for (name, isPrefix, size) in page {
            xml += isPrefix
                ? "<CommonPrefixes><Prefix>\(Self.esc(name))</Prefix></CommonPrefixes>"
                : "<Contents><Key>\(Self.esc(name))</Key><Size>\(size)</Size><ETag>&quot;\(etags["\(bucket)/\(name)"] ?? "etag")&quot;</ETag></Contents>"
        }
        xml += "</ListBucketResult>"
        return Data(xml.utf8)
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func error(_ status: Int, _ code: String?) -> (Int, [String: String], Data, URLError.Code?) {
        guard let code else { return (status, [:], Data(), nil) }
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>\(code)</Code><Message>fake \(code)</Message><RequestId>req-123</RequestId></Error>"
        return (status, ["Content-Type": "application/xml"], Data(xml.utf8), nil)
    }
}

final class FakeS3Protocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            body = Self.read(stream)
        }
        let (status, headers, data, urlError) = FakeS3.shared.handle(request, body: body)
        if let urlError {
            client?.urlProtocol(self, didFailWithError: URLError(urlError))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
