import Foundation

/// S3-backed blob store used by the vault layer.
///
/// Product mode is **remote-only**: durable success means `putObject` / `deleteObject`
/// completed on this store (MinIO/S3). Local DirectoryObjectStore is for tests and
/// explicit Local mode only; never treat CloudStorage materialization as the vault.
public protocol ObjectStore: Sendable {
    func getObject(key: String) async throws -> Data
    func getObject(key: String, to fileURL: URL) async throws
    func headObject(key: String) async throws -> ListedObject
    func listImmediate(prefix: String) async throws -> PrefixListing
    func putObject(key: String, data: Data) async throws
    func putObject(key: String, from fileURL: URL) async throws
    func deleteObject(key: String) async throws
    /// Conditional write. Returns the new ETag when the store reports one.
    /// Throws ObjectStoreError.preconditionFailed when the condition does not hold;
    /// nothing is written in that case.
    func putObject(key: String, data: Data, condition: WriteCondition) async throws -> String?
    func putObject(key: String, from fileURL: URL, condition: WriteCondition) async throws -> String?
    /// Copies one object (ciphertext stays ciphertext). The default downloads and re-uploads.
    func copyObject(from sourceKey: String, to destinationKey: String, condition: WriteCondition) async throws
}

/// Guards against overwriting someone else's change (cross-platform rule: every overwrite
/// uses If-Match with the last-known ETag, every create uses If-None-Match: *).
public enum WriteCondition: Sendable, Equatable {
    /// Unconditional (backups that intentionally replace their own copies).
    case none
    /// Create only: fail if the key already exists.
    case ifNoneMatch
    /// Overwrite only if the current object still has this ETag.
    case ifMatch(String)

    /// Normalized ETag: no quotes, no weak prefix.
    public static func normalize(_ eTag: String) -> String {
        var e = eTag.trimmingCharacters(in: .whitespaces)
        if e.hasPrefix("W/") { e.removeFirst(2) }
        return e.replacingOccurrences(of: "\"", with: "")
    }
}

extension ObjectStore {
    /// Default HEAD: download the object. Real S3 stores override this.
    public func headObject(key: String) async throws -> ListedObject {
        let data = try await getObject(key: key)
        return ListedObject(key: key, size: Int64(data.count), eTag: nil)
    }

    public func putObject(key: String, from fileURL: URL) async throws {
        let data = try Data(contentsOf: fileURL)
        try await putObject(key: key, data: data)
    }

    /// HEAD-compare check, used directly by stores without conditional requests and as
    /// the fallback for S3 servers that ignore If-Match / If-None-Match.
    public func verify(_ condition: WriteCondition, key: String) async throws {
        switch condition {
        case .none:
            return
        case .ifNoneMatch:
            do {
                _ = try await headObject(key: key)
            } catch ObjectStoreError.notFound {
                return
            }
            throw ObjectStoreError.preconditionFailed(key)
        case .ifMatch(let expected):
            let current: ListedObject
            do {
                current = try await headObject(key: key)
            } catch ObjectStoreError.notFound {
                throw ObjectStoreError.preconditionFailed(key)
            }
            if let eTag = current.eTag, WriteCondition.normalize(eTag) != WriteCondition.normalize(expected) {
                throw ObjectStoreError.preconditionFailed(key)
            }
        }
    }

    public func putObject(key: String, data: Data, condition: WriteCondition) async throws -> String? {
        try await verify(condition, key: key)
        try await putObject(key: key, data: data)
        return try? await headObject(key: key).eTag
    }

    public func putObject(key: String, from fileURL: URL, condition: WriteCondition) async throws -> String? {
        try await verify(condition, key: key)
        try await putObject(key: key, from: fileURL)
        return try? await headObject(key: key).eTag
    }

    public func copyObject(from sourceKey: String, to destinationKey: String, condition: WriteCondition) async throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cryptomako-copy-\(UUID().uuidString).c9r")
        defer { try? FileManager.default.removeItem(at: temp) }
        try await getObject(key: sourceKey, to: temp)
        _ = try await putObject(key: destinationKey, from: temp, condition: condition)
    }
}

public struct PrefixListing: Sendable {
    public var objects: [ListedObject]
    public var commonPrefixes: [String]

    public init(objects: [ListedObject] = [], commonPrefixes: [String] = []) {
        self.objects = objects
        self.commonPrefixes = commonPrefixes
    }
}

public struct ListedObject: Sendable {
    public var key: String
    public var size: Int64
    public var eTag: String?

    public init(key: String, size: Int64, eTag: String? = nil) {
        self.key = key
        self.size = size
        self.eTag = eTag
    }
}

public enum ObjectStoreError: Error, LocalizedError {
    case notFound(String)
    /// Non-transient transport/config failure (bad URL, TLS, unexpected HTTP 4xx…). Fail closed.
    case transport(String)
    /// HTTP 401/403 (credentials, SigV4 signature, clock skew, bucket policy). Never retried; fail closed.
    case accessDenied(String)
    /// Transient network drop or HTTP 5xx that persisted after the PUT retry budget.
    /// Safe to isolate to the one file (siblings keep going); next run retries it.
    case unavailable(String)
    /// HTTP 412 (or a HEAD-compare mismatch): the object changed or already exists.
    /// Nothing was written; callers save a conflict copy instead.
    case preconditionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let key):
            return "object not found: \(key)"
        case .preconditionFailed(let key):
            return "changed on the server since it was last read: \(key)"
        case .transport(let message), .accessDenied(let message), .unavailable(let message):
            return message
        }
    }

    /// True for HTTP 401/403 (auth/signature) — callers must fail closed.
    public var isAuthFailure: Bool {
        if case .accessDenied = self { return true }
        return false
    }

    public var isPreconditionFailure: Bool {
        if case .preconditionFailed = self { return true }
        return false
    }
}
