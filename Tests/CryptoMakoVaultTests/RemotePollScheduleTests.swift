import CryptoMakoShared
import Foundation
import XCTest

/// Remote-change poll schedule (macOS 1.2.9 parity) and Files location renames.
final class RemotePollScheduleTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testFirstCheckIsImmediate() {
        let s = RemotePollSchedule()
        XCTAssertTrue(s.canCheck(now: t0))
        XCTAssertTrue(s.isDue(now: t0))
        XCTAssertEqual(s.nextDelay(now: t0), 0)
    }

    func testThirtySecondsStretchingToSixtyWhenIdle() {
        var s = RemotePollSchedule()
        s.record(.changed, at: t0)
        XCTAssertEqual(s.nextDelay(now: t0), 30)
        XCTAssertFalse(s.isDue(now: at(29)))
        XCTAssertTrue(s.isDue(now: at(30)))
        s.record(.unchanged, at: at(30))
        XCTAssertEqual(s.nextDelay(now: at(30)), 60, "nothing changed: stretch to 60 s")
        s.record(.unchanged, at: at(90))
        XCTAssertEqual(s.interval, 60, "stays at 60 while idle")
        s.record(.changed, at: at(150))
        XCTAssertEqual(s.interval, 30, "back to 30 s after a change")
    }

    func testBackoffDoublesToFiveMinutesOnErrors() {
        var s = RemotePollSchedule()
        var now: TimeInterval = 0
        var seen: [TimeInterval] = []
        for _ in 0..<6 {
            s.record(.failed, at: at(now))
            seen.append(s.interval)
            now += s.interval
        }
        XCTAssertEqual(seen, [60, 120, 240, 300, 300, 300])
        s.record(.unchanged, at: at(now))
        XCTAssertEqual(s.interval, 60, "recovers once a check succeeds")
        s.record(.failed, at: at(now + 60))
        s.record(.changed, at: at(now + 200))
        XCTAssertEqual(s.interval, 30)
    }

    func testFolderOpenReturnsToThirtySeconds() {
        var s = RemotePollSchedule()
        s.record(.failed, at: t0)
        s.record(.failed, at: at(60))
        XCTAssertEqual(s.interval, 120)
        s.folderOpened()
        XCTAssertEqual(s.interval, 30)
        XCTAssertEqual(s.nextDelay(now: at(60)), 30, "30 s after the last check, not immediately")
    }

    func testNeverTwiceWithinFifteenSeconds() {
        var s = RemotePollSchedule()
        s.record(.changed, at: t0)
        XCTAssertFalse(s.canCheck(now: at(14.9)), "unlock/foreground right after a check is skipped")
        XCTAssertTrue(s.canCheck(now: at(15)))
        s.folderOpened()
        XCTAssertFalse(s.isDue(now: at(10)))
    }

    func testResetOnUnlockChecksImmediately() {
        var s = RemotePollSchedule()
        s.record(.failed, at: t0)
        s.reset()
        XCTAssertNil(s.lastCheck)
        XCTAssertEqual(s.interval, 30)
        XCTAssertTrue(s.isDue(now: at(1)))
    }

    // MARK: Files location names

    func testExistingDomainsAreRenamedToCryptoMakoDashVaultName() {
        var home = VaultProfile(name: "Home", settings: VaultSettings())
        home.domainIdentifier = "cryptomako.ios.jti-home"
        var work = VaultProfile(name: "Work", settings: VaultSettings())
        work.domainIdentifier = "cryptomako.ios.jti-work"
        work.finderName = "My Work"
        var legacy = VaultProfile(name: VaultProfilesStore.legacyDisplayName, settings: VaultSettings(), usesLegacyStorage: true)
        legacy.domainIdentifier = "cryptomako.ios.jti-legacy"
        let registered: [FilesDomainNaming.Registered] = [
            .init(identifier: "cryptomako.ios.jti-home", displayName: "Home"),
            .init(identifier: "cryptomako.ios.jti-work", displayName: "My Work"),
            .init(identifier: "cryptomako.ios.jti-legacy", displayName: "CryptoMako"),
            .init(identifier: "cryptomako.ios.orphan", displayName: "Old"),
            .init(identifier: "other.app.domain", displayName: "Else"),
        ]
        let renames = FilesDomainNaming.renames(registered: registered, profiles: [home, work, legacy])
        XCTAssertEqual(renames, [
            "cryptomako.ios.jti-home": "CryptoMako - Home",
            "cryptomako.ios.jti-legacy": "CryptoMako - Vault",
        ], "custom names, orphans and other apps' domains are left alone")
        let settled = FilesDomainNaming.renames(
            registered: [.init(identifier: "cryptomako.ios.jti-home", displayName: "CryptoMako - Home")],
            profiles: [home]
        )
        XCTAssertTrue(settled.isEmpty)
    }
}

