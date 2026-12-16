import Foundation

/// When the app re-checks the bucket for changes made on other devices (foreground
/// and unlocked only; matches CryptoMako macOS 1.2.9):
/// - every 30 s, stretching to 60 s while nothing changes;
/// - backing off (doubling) up to 5 min when offline or on errors;
/// - back to 30 s after any change or folder open;
/// - immediately on unlock and on foreground;
/// - never twice within 15 s.
public struct RemotePollSchedule: Equatable, Sendable {
    public static let base: TimeInterval = 30
    public static let idle: TimeInterval = 60
    public static let maxBackoff: TimeInterval = 300
    public static let minimumGap: TimeInterval = 15

    public enum Outcome: Sendable { case changed, unchanged, failed }

    public private(set) var lastCheck: Date?
    public private(set) var interval: TimeInterval = base

    public init() {}

    /// False when the previous check was less than 15 s ago (any reason).
    public func canCheck(now: Date) -> Bool {
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= Self.minimumGap
    }

    /// True when the periodic check is due.
    public func isDue(now: Date) -> Bool {
        nextDelay(now: now) <= 0 && canCheck(now: now)
    }

    /// Seconds until the next periodic check (0 = now).
    public func nextDelay(now: Date) -> TimeInterval {
        guard let lastCheck else { return 0 }
        let wait = max(interval, Self.minimumGap)
        return max(0, lastCheck.addingTimeInterval(wait).timeIntervalSince(now))
    }

    public mutating func record(_ outcome: Outcome, at now: Date) {
        lastCheck = now
        switch outcome {
        case .changed:
            interval = Self.base
        case .unchanged:
            interval = Self.idle
        case .failed:
            interval = min(Self.maxBackoff, max(Self.base, interval) * 2)
        }
    }

    /// A folder was opened: next check 30 s after the last one (not immediately).
    public mutating func folderOpened() {
        interval = Self.base
    }

    /// Unlock / lock: forget history so the next check runs right away at 30 s pacing.
    public mutating func reset() {
        lastCheck = nil
        interval = Self.base
    }
}

/// Files location names: existing domains whose display name differs from the vault's
/// current filesName ("CryptoMako - <vault name>" unless the user picked one). They're
/// renamed in place (same identifier), which keeps downloaded copies.
public enum FilesDomainNaming {
    public struct Registered: Equatable, Sendable {
        public var identifier: String
        public var displayName: String
        public init(identifier: String, displayName: String) {
            self.identifier = identifier
            self.displayName = displayName
        }
    }

    /// identifier -> new display name, only for domains a vault claims; never touches
    /// unclaimed or non-CryptoMako domains.
    public static func renames(registered: [Registered], profiles: [VaultProfile]) -> [String: String] {
        var result: [String: String] = [:]
        for domain in registered where domain.identifier.hasPrefix(VaultProfilesStore.domainPrefix) {
            guard let profile = profiles.first(where: { $0.domainIdentifier == domain.identifier }) else { continue }
            if domain.displayName != profile.filesName { result[domain.identifier] = profile.filesName }
        }
        return result
    }
}

