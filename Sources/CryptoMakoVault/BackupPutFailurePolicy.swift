import CryptoMakoS3
import Foundation

/// Per-file failure policy for Backup / Sync puts (Mac PR #48 parity).
///
/// - Isolatable: the remote stayed unavailable after `S3ObjectStore`'s PUT retries
///   (network drop / HTTP 5xx), or the local source file vanished / became unreadable
///   between the scan and the upload. Record it, keep uploading the siblings, report at the end.
/// - Fail closed (abort the whole run): cancellation, auth (HTTP 401/403, SigV4 signature),
///   vault crypto / masterkey / config errors, and anything unrecognised.
public enum BackupPutFailurePolicy {
    public enum Decision: Equatable, Sendable {
        case cancel
        case isolate
        case failClosed
    }

    public static func classify(_ error: Error) -> Decision {
        if error is CancellationError { return .cancel }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return .cancel }

        if let store = error as? ObjectStoreError {
            return classify(store)
        }
        if let vault = error as? VaultError {
            if case .store(let store) = vault { return classify(store) }
            // unlockFailed / invalidJWT / missingMasterkey / format / path errors.
            return .failClosed
        }
        // Local source file disappeared or lost permission after the scan.
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case CocoaError.fileNoSuchFile.rawValue,
                 CocoaError.fileReadNoSuchFile.rawValue,
                 CocoaError.fileReadNoPermission.rawValue:
                return .isolate
            default:
                return .failClosed
            }
        }
        return .failClosed
    }

    private static func classify(_ store: ObjectStoreError) -> Decision {
        switch store {
        case .unavailable, .preconditionFailed:
            // Someone else changed that one file: skip it, keep the run going.
            return .isolate
        case .accessDenied, .transport, .notFound:
            return .failClosed
        }
    }
}

/// One file that could not be uploaded in a Backup / Sync run.
public struct BackupPutFailure: Equatable, Sendable {
    public var relativePath: String
    public var detail: String

    public init(relativePath: String, detail: String) {
        self.relativePath = relativePath
        self.detail = detail
    }
}

/// Collects isolated per-file failures and trips a breaker when the remote looks down
/// (many consecutive isolated failures), so a dead endpoint does not grind through
/// every remaining file's full retry budget.
public struct BackupPutFailureLedger: Sendable {
    public private(set) var failures: [BackupPutFailure] = []
    public private(set) var consecutiveFailures = 0
    public let consecutiveFailureLimit: Int

    public init(consecutiveFailureLimit: Int = 8) {
        self.consecutiveFailureLimit = max(1, consecutiveFailureLimit)
    }

    public mutating func noteSuccess() {
        consecutiveFailures = 0
    }

    /// Records the failure. Returns `true` when the breaker trips (stop the run).
    @discardableResult
    public mutating func noteFailure(relativePath: String, error: Error) -> Bool {
        failures.append(BackupPutFailure(relativePath: relativePath, detail: error.localizedDescription))
        consecutiveFailures += 1
        return consecutiveFailures >= consecutiveFailureLimit
    }

    /// Apply `BackupPutFailurePolicy` to one file's put error:
    /// - cancel → throws `CancellationError`
    /// - fail closed (auth / vault / crypto / unknown) → rethrows `error`
    /// - isolate → records it and returns, unless the breaker trips (`BackupRunError.remoteUnavailable`)
    public mutating func absorb(_ error: Error, relativePath: String) throws {
        switch BackupPutFailurePolicy.classify(error) {
        case .cancel:
            throw CancellationError()
        case .failClosed:
            throw error
        case .isolate:
            if noteFailure(relativePath: relativePath, error: error) {
                throw BackupRunError.remoteUnavailable(
                    failedFiles: consecutiveFailures,
                    lastDetail: error.localizedDescription
                )
            }
        }
    }

    public var isEmpty: Bool { failures.isEmpty }

    /// Short user-facing summary (first few paths).
    public func summary(maxPaths: Int = 3) -> String {
        guard !failures.isEmpty else { return "" }
        let shown = failures.prefix(maxPaths).map(\.relativePath).joined(separator: ", ")
        let more = failures.count > maxPaths ? " +\(failures.count - maxPaths) more" : ""
        return "\(failures.count) file(s) failed to upload after retries: \(shown)\(more). Run again to retry them."
    }
}

public enum BackupRunError: Error, LocalizedError, Equatable {
    /// Too many files in a row failed after retries — the vault endpoint looks unreachable.
    case remoteUnavailable(failedFiles: Int, lastDetail: String)

    public var errorDescription: String? {
        switch self {
        case .remoteUnavailable(let count, let detail):
            return "Stopped after \(count) file(s) failed in a row (vault storage unreachable): \(detail)"
        }
    }
}
