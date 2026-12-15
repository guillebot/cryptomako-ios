import Foundation

/// Records which vaults are unlocked in the app since the device last started, so the
/// File Provider can honor "Keep in Files after CryptoMako closes" = off.
public enum AppUnlockMarker {
    private static let key = "appUnlockedVaults"

    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppIdentifiers.appGroup) }

    /// Seconds since 1970 when the device booted (kern.boottime).
    public static var bootTime: Int {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return 0 }
        return Int(tv.tv_sec)
    }

    public static func markUnlocked(vaultID: String, store: UserDefaults? = nil) {
        guard let d = store ?? defaults else { return }
        var all = d.dictionary(forKey: key) as? [String: Int] ?? [:]
        all[vaultID] = bootTime
        d.set(all, forKey: key)
    }

    public static func clear(vaultID: String, store: UserDefaults? = nil) {
        guard let d = store ?? defaults else { return }
        var all = d.dictionary(forKey: key) as? [String: Int] ?? [:]
        all[vaultID] = nil
        d.set(all, forKey: key)
    }

    /// True when the app unlocked this vault since the last device start.
    public static func isUnlockedInApp(vaultID: String, store: UserDefaults? = nil) -> Bool {
        guard let d = store ?? defaults,
              let stamp = (d.dictionary(forKey: key) as? [String: Int])?[vaultID] else { return false }
        return abs(stamp - bootTime) <= 2
    }
}
