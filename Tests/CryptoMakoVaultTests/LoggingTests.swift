import CryptoMakoShared
import Foundation
import XCTest

final class LoggingTests: XCTestCase {
    func testLogLevelContractOrderingAndAllows() {
        XCTAssertEqual(LogLevel.defaultLevel, .warning)
        XCTAssertEqual(LogLevel.selectable, [.error, .warning, .info, .debug])

        // `off` writes nothing.
        for msg in LogLevel.allCases {
            XCTAssertFalse(LogLevel.off.allows(msg))
            XCTAssertFalse(msg.allows(.off))
        }

        // `error` allows only error.
        XCTAssertTrue(LogLevel.error.allows(.error))
        XCTAssertFalse(LogLevel.error.allows(.warning))
        XCTAssertFalse(LogLevel.error.allows(.info))
        XCTAssertFalse(LogLevel.error.allows(.debug))

        // `warning` allows error + warning.
        XCTAssertTrue(LogLevel.warning.allows(.error))
        XCTAssertTrue(LogLevel.warning.allows(.warning))
        XCTAssertFalse(LogLevel.warning.allows(.info))
        XCTAssertFalse(LogLevel.warning.allows(.debug))

        // `info` allows error + warning + info.
        XCTAssertTrue(LogLevel.info.allows(.error))
        XCTAssertTrue(LogLevel.info.allows(.warning))
        XCTAssertTrue(LogLevel.info.allows(.info))
        XCTAssertFalse(LogLevel.info.allows(.debug))

        // `debug` allows everything except `.off`.
        XCTAssertTrue(LogLevel.debug.allows(.error))
        XCTAssertTrue(LogLevel.debug.allows(.warning))
        XCTAssertTrue(LogLevel.debug.allows(.info))
        XCTAssertTrue(LogLevel.debug.allows(.debug))
    }

    func testLogLevelLenientParsingAndDecoding() throws {
        XCTAssertEqual(LogLevel(prefsValue: "OFF"), .off)
        XCTAssertEqual(LogLevel(prefsValue: "  Error "), .error)
        XCTAssertEqual(LogLevel(prefsValue: "warn"), .warning)
        XCTAssertEqual(LogLevel(prefsValue: "WARN"), .warning)
        XCTAssertEqual(LogLevel(prefsValue: "Warning"), .warning)
        XCTAssertEqual(LogLevel(prefsValue: "INFO"), .info)
        XCTAssertEqual(LogLevel(prefsValue: "Debug"), .debug)
        XCTAssertNil(LogLevel(prefsValue: "verbose"))
        XCTAssertNil(LogLevel(prefsValue: ""))

        struct Box: Decodable { let logLevel: LogLevel }
        XCTAssertEqual(try JSONDecoder().decode(Box.self, from: Data(#"{"logLevel":"WARN"}"#.utf8)).logLevel, .warning)
        XCTAssertEqual(try JSONDecoder().decode(Box.self, from: Data(#"{"logLevel":"bogus"}"#.utf8)).logLevel, .warning)
        XCTAssertEqual(try JSONDecoder().decode(Box.self, from: Data(#"{"logLevel":123}"#.utf8)).logLevel, .warning)
        XCTAssertEqual(try JSONDecoder().decode(Box.self, from: Data(#"{"logLevel":true}"#.utf8)).logLevel, .warning)
    }

    func testAppPreferencesLogLevelRoundTripAndLenientDecode() throws {
        var prefs = AppPreferences.default
        XCTAssertEqual(prefs.logLevel, .warning)

        prefs.logLevel = .debug
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: data)
        XCTAssertEqual(decoded.logLevel, .debug)

        // Missing key -> default warning.
        let missing = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(missing.logLevel, .warning)

        // Unknown string or wrong type -> default warning, other fields preserved.
        let unknown = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"proxyMode":"direct","logLevel":"noisy"}"#.utf8)
        )
        XCTAssertEqual(unknown.proxyMode, .direct)
        XCTAssertEqual(unknown.logLevel, .warning)

        let wrongType = try JSONDecoder().decode(
            AppPreferences.self,
            from: Data(#"{"proxyMode":"direct","logLevel":42}"#.utf8)
        )
        XCTAssertEqual(wrongType.proxyMode, .direct)
        XCTAssertEqual(wrongType.logLevel, .warning)
    }

    func testLogLevelGateMatchesAppGroupAndReloadsLive() throws {
        XCTAssertEqual(LogLevelGate.appGroup, AppIdentifiers.appGroup)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cryptomako-loggate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("app-preferences.json")
        final class Clock: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_700_000_000)
        }
        let clock = Clock()
        let gate = LogLevelGate(fileURL: file, refreshInterval: 2, now: { clock.now })

        // Missing file -> default warning.
        XCTAssertEqual(gate.level, .warning)

        // Write `debug`, advance clock past refresh interval -> picks up live.
        try Data(#"{"logLevel":"debug"}"#.utf8).write(to: file, options: .atomic)
        clock.now = clock.now.addingTimeInterval(3)
        XCTAssertEqual(gate.level, .debug)

        // Write `off`, invalidate -> picks up immediately without waiting.
        try Data(#"{"logLevel":"off"}"#.utf8).write(to: file, options: .atomic)
        gate.invalidate()
        XCTAssertEqual(gate.level, .off)
        XCTAssertFalse(gate.allows(.error))

        // Corrupt JSON -> falls back to default warning.
        try Data("{not json".utf8).write(to: file, options: .atomic)
        gate.invalidate()
        XCTAssertEqual(gate.level, .warning)
    }

    func testCMLogGatesByLevel() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cryptomako-cmlog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("app-preferences.json")
        let gate = LogLevelGate(fileURL: file, refreshInterval: 0)
        let logger = CMLog(category: "test", gate: gate)

        try Data(#"{"logLevel":"off"}"#.utf8).write(to: file, options: .atomic)
        gate.invalidate()
        XCTAssertNil(logger.error)
        XCTAssertNil(logger.warning)
        XCTAssertNil(logger.info)
        XCTAssertNil(logger.debug)

        try Data(#"{"logLevel":"warning"}"#.utf8).write(to: file, options: .atomic)
        gate.invalidate()
        XCTAssertNotNil(logger.error)
        XCTAssertNotNil(logger.warning)
        XCTAssertNil(logger.info)
        XCTAssertNil(logger.debug)

        try Data(#"{"logLevel":"debug"}"#.utf8).write(to: file, options: .atomic)
        gate.invalidate()
        XCTAssertNotNil(logger.error)
        XCTAssertNotNil(logger.warning)
        XCTAssertNotNil(logger.info)
        XCTAssertNotNil(logger.debug)
    }

    func testLogRedactionScrubsSensitiveValues() {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJqdGkiOiIxMjM0NSJ9.signature_here_1234567890"
        let raw = #"Failed to open "secret-tax-return.pdf" at /Users/guille/Documents/secret.pdf via https://user:pass@s3.example.com/bucket/key?X-Amz-Signature=abcdef token="# + jwt + " key=AKIAIOSFODNN7EXAMPLE"
        let scrubbed = LogRedaction.scrub(raw)

        XCTAssertFalse(scrubbed.contains("secret-tax-return.pdf"))
        XCTAssertFalse(scrubbed.contains("/Users/guille"))
        XCTAssertFalse(scrubbed.contains("user:pass"))
        XCTAssertFalse(scrubbed.contains("X-Amz-Signature"))
        XCTAssertFalse(scrubbed.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(scrubbed.contains("AKIAIOSFODNN7EXAMPLE"))
        XCTAssertTrue(scrubbed.contains("https://s3.example.com/<redacted>"))
        XCTAssertTrue(scrubbed.contains("<jwt>"))
        XCTAssertTrue(scrubbed.contains("<key>"))

        let err = NSError(domain: "TestDomain", code: 42, userInfo: [NSLocalizedDescriptionKey: "Cannot read \"private.txt\""])
        let described = LogRedaction.describe(err)
        XCTAssertTrue(described.contains("TestDomain"))
        XCTAssertTrue(described.contains("42"))
        XCTAssertFalse(described.contains("private.txt"))
    }
}
