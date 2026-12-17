import CryptoMakoShared
import Foundation
import OSLog

/// Exports recent CryptoMako app entries from the iOS unified log (`OSLogStore`) to a
/// temporary file with mode `0600`. Values logged with `.private` stay redacted.
enum LogExporter {
    static func exportRecentLogs(lastHours: Int = 24) throws -> URL {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let since = Date().addingTimeInterval(-Double(max(1, min(lastHours, 24 * 7))) * 3600)
        let position = store.position(date: since)
        let predicate = NSPredicate(format: "subsystem == %@", CMLog.subsystem)
        let entries = try store.getEntries(at: position, matching: predicate)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var lines: [String] = [
            "# CryptoMako iOS diagnostic logs (subsystem: \(CMLog.subsystem))",
            "# Exported: \(iso.string(from: Date()))",
            "# Scope: CryptoMako app process (last \(lastHours)h). Private values remain redacted.",
            "# For Files extension logs, inspect subsystem \(CMLog.subsystem) in Console.app or sysdiagnose.",
            "",
        ]
        var count = 0
        for entry in entries {
            guard let log = entry as? OSLogEntryLog else { continue }
            let lvl: String
            switch log.level {
            case .debug: lvl = "DEBUG"
            case .info, .notice: lvl = "INFO"
            case .error, .fault: lvl = "ERROR"
            default: lvl = "LOG"
            }
            lines.append("\(iso.string(from: log.date)) [\(lvl)] [\(log.category)] \(log.composedMessage)")
            count += 1
        }
        if count == 0 {
            lines.append("(No log entries recorded in this app session during the last \(lastHours) hours.)")
        }

        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "cryptomako-ios-logs-\(stamp.string(from: Date())).log"
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CryptoMakoLogExports", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var url = dir.appendingPathComponent(filename)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }
}
