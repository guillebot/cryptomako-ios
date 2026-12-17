import Foundation

/// Current `logLevel`, read from the app-group `app-preferences.json` shared by the
/// iOS app, the File Provider extension, and the Share extension.
///
/// The level is re-checked at most every `refreshInterval` seconds (checking only the
/// file's modification date and size unless they changed), so a change in Settings
/// reaches a running extension within ~2 seconds without a restart. A missing or
/// unreadable file falls back to the default level (`warning`).
public final class LogLevelGate: @unchecked Sendable {
    /// Must match `AppIdentifiers.appGroup` (verified by LoggingTests).
    public static let appGroup = "group.net.gschimmel.cryptomako.ios"
    public static let preferencesFileName = "app-preferences.json"

    public static var defaultFileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent(preferencesFileName)
    }

    public static let shared = LogLevelGate(fileURL: defaultFileURL)

    private let lock = NSLock()
    private let fileURL: URL?
    private let refreshInterval: TimeInterval
    private let now: @Sendable () -> Date
    private var cached: LogLevel = .defaultLevel
    private var lastCheck: Date = .distantPast
    private var lastStamp: FileStamp?

    private struct FileStamp: Equatable {
        let modified: Date?
        let size: Int?
    }

    private struct LevelOnly: Decodable {
        let logLevel: LogLevel?
    }

    public init(
        fileURL: URL?,
        refreshInterval: TimeInterval = 2,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.fileURL = fileURL
        self.refreshInterval = refreshInterval
        self.now = now
    }

    /// The level in force now.
    public var level: LogLevel {
        lock.lock()
        defer { lock.unlock() }
        let t = now()
        if t.timeIntervalSince(lastCheck) >= refreshInterval || t < lastCheck {
            lastCheck = t
            reloadLocked()
        }
        return cached
    }

    public func allows(_ message: LogLevel) -> Bool {
        level.allows(message)
    }

    /// Force a re-read on the next check (called immediately after Settings saves).
    public func invalidate() {
        lock.lock()
        lastCheck = .distantPast
        lastStamp = nil
        lock.unlock()
    }

    private func reloadLocked() {
        guard let url = fileURL else {
            cached = .defaultLevel
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let attrs else {
            cached = .defaultLevel
            lastStamp = nil
            return
        }
        let stamp = FileStamp(
            modified: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.intValue
        )
        if stamp == lastStamp { return }
        lastStamp = stamp
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LevelOnly.self, from: data)
        else {
            cached = .defaultLevel
            return
        }
        cached = decoded.logLevel ?? .defaultLevel
    }
}
