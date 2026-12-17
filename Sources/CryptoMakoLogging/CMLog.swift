import Foundation
import os

/// `os.Logger` behind the shared `logLevel` gate.
///
/// Each property returns the logger only when that level is enabled, so call sites keep
/// `os.Logger`'s compile-time privacy annotations and skip building messages when the
/// level is disabled:
///
///     log.debug?.debug("listed \(count, privacy: .public) items in \(dirId, privacy: .private(mask: .hash))")
///     log.error?.error("unlock failed: \(LogRedaction.describe(error), privacy: .public)")
///
/// `notice` messages map to `info`, `fault` maps to `error`.
/// Never log cleartext names, paths, keys, JWTs, passwords, or share strings with
/// `privacy: .public`; use `.private` / `.private(mask: .hash)` or `LogRedaction`.
public struct CMLog: Sendable {
    public static let subsystem = "net.gschimmel.cryptomako.ios"

    public let category: String
    private let logger: Logger
    private let gate: LogLevelGate

    public init(category: String, gate: LogLevelGate = .shared) {
        self.category = category
        self.logger = Logger(subsystem: Self.subsystem, category: category)
        self.gate = gate
    }

    public func enabled(_ level: LogLevel) -> Bool { gate.allows(level) }

    public var error: Logger? { gate.allows(.error) ? logger : nil }
    public var warning: Logger? { gate.allows(.warning) ? logger : nil }
    public var info: Logger? { gate.allows(.info) ? logger : nil }
    public var debug: Logger? { gate.allows(.debug) ? logger : nil }
}
