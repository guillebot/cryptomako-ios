import Foundation

// MARK: - "Leave no traces when locked"
//
// A vault with the per-vault setting on leaves nothing readable about its contents on
// this device once it is locked: the Files replica, change-tracking snapshots (which
// hold cleartext folder names, ciphertext keys and ETags), backup sync fingerprints
// (cleartext relative paths), transfer status (last file name), leftover temp files and
// staged share imports are deleted. Connection settings (vaults.json) and the saved
// Keychain credentials stay, as do the user's Backup source list.
//
// Files are deleted, not overwritten: iOS encrypts flash storage per file (Data
// Protection), so overwriting is neither needed nor possible. Copies the user exported
// to other apps are outside CryptoMako's control.

/// Where a vault's local artifacts live. Tests point every root at a scratch folder.
public struct TraceLocations: Sendable {
    public var appGroup: URL?
    public var temporary: URL
    public var caches: URL?
    public var applicationSupport: URL?
    public var documents: URL?

    public init(appGroup: URL?, temporary: URL, caches: URL? = nil, applicationSupport: URL? = nil, documents: URL? = nil) {
        self.appGroup = appGroup
        self.temporary = temporary
        self.caches = caches
        self.applicationSupport = applicationSupport
        self.documents = documents
    }

    public static var live: TraceLocations {
        let fm = FileManager.default
        return TraceLocations(
            appGroup: fm.containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup),
            temporary: fm.temporaryDirectory,
            caches: fm.urls(for: .cachesDirectory, in: .userDomainMask).first,
            applicationSupport: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
            documents: fm.urls(for: .documentDirectory, in: .userDomainMask).first
        )
    }

    public var changesDirectory: URL? {
        appGroup?.appendingPathComponent("FileProviderChanges", isDirectory: true)
    }

    public var shareInbox: URL? {
        appGroup?.appendingPathComponent(AppIdentifiers.shareInboxFolderName, isDirectory: true)
    }

    public var backupSyncState: URL? { appGroup?.appendingPathComponent("backup-sync-state.json") }
    public var transferMetrics: URL? { appGroup?.appendingPathComponent("transfer-metrics.json") }
    public var pendingClears: URL? { appGroup?.appendingPathComponent(PendingTraceClears.fileName) }
    public var profiles: URL? { appGroup?.appendingPathComponent(VaultProfilesStore.fileName) }
}

/// Excludes a file or folder from device and iCloud backups.
public enum BackupExclusion {
    @discardableResult
    public static func exclude(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutable.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    public static func isExcluded(_ url: URL) -> Bool {
        // Re-read from disk: resource values are cached per URL instance.
        let fresh = URL(fileURLWithPath: url.path)
        return (try? fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) ?? false
    }

    /// A vault with "Leave no traces when locked" keeps every cleartext-revealing artifact
    /// out of backups, even while it is unlocked. Shared files (backup sync state, transfer
    /// status) are excluded while any vault has the setting on.
    public static func applyForNoTracesVaults(store: VaultProfilesStore?, locations: TraceLocations = .live) {
        guard let store else { return }
        let noTraces = store.profiles.filter(\.leavesNoTracesWhenLocked)
        guard !noTraces.isEmpty else { return }
        for profile in noTraces {
            for domain in domainIdentifiers(for: profile, store: store) {
                if let file = changeFile(domain: domain, locations: locations) { exclude(file) }
            }
            if let dir = locations.shareInbox?.appendingPathComponent(profile.id, isDirectory: true) { exclude(dir) }
        }
        if let dir = locations.changesDirectory { exclude(dir) }
        if let url = locations.backupSyncState { exclude(url) }
        if let url = locations.transferMetrics { exclude(url) }
        if let url = locations.shareInbox { exclude(url) }
    }

    /// Domain identifiers a vault may own (recorded one, or the legacy fallback).
    public static func domainIdentifiers(for profile: VaultProfile, store: VaultProfilesStore) -> [String] {
        if let id = profile.domainIdentifier { return [id] }
        return []
    }

    public static func changeFile(domain: String, locations: TraceLocations) -> URL? {
        let safe = domain.replacingOccurrences(of: "/", with: "_")
        return locations.changesDirectory?.appendingPathComponent("changes-\(safe).json")
    }
}

/// Which registered Files locations to remove before (re-)adding a vault's own domain:
/// that domain itself (re-added fresh) and orphans no vault claims. Never a domain
/// another vault on this device claims, and never anything outside this app's prefix.
public enum FilesDomainPlan {
    public static func toRemoveBeforeAdding(ownID: String, registered: [String], claimed: Set<String>) -> [String] {
        registered.filter { id in
            id.hasPrefix(VaultProfilesStore.domainPrefix) && (id == ownID || !claimed.contains(id))
        }
    }
}

/// The File Provider domains, behind a protocol so tests can fake them.
public protocol FileProviderDomainManaging: Sendable {
    /// Identifiers of the domains currently registered by this app.
    func registeredDomainIdentifiers() async -> [String]
    /// Items the system still has to upload for this domain (unsynced local edits).
    /// Throws when it can't tell; callers treat that as "maybe pending".
    func pendingItemCount(domainIdentifier: String) async throws -> Int
    /// Remove the domain and delete all of its replica data (downloaded copies, listing).
    func removeDomainDeletingAllData(identifier: String) async throws
}

/// Unsynced local work that a clear must not throw away.
public struct UnsyncedWork: Equatable, Sendable {
    /// Files shared to this vault (or unassigned) that haven't been imported yet.
    public var stagedShareImports: Int = 0
    /// Items in the Files replica not yet uploaded.
    public var pendingFileProviderItems: Int = 0
    /// The pending set couldn't be read while the Files location exists.
    public var pendingUnknown: Bool = false
    /// An upload, import or backup started in the app is still running.
    public var appTransferActive: Bool = false

    public init() {}

    public var isEmpty: Bool {
        stagedShareImports == 0 && pendingFileProviderItems == 0 && !pendingUnknown && !appTransferActive
    }

    /// Plain-language list for the warning.
    public var reasons: [String] {
        var out: [String] = []
        if appTransferActive { out.append("an upload or backup is still running") }
        if pendingFileProviderItems > 0 {
            out.append(pendingFileProviderItems == 1 ? "1 change in the Files app hasn't been uploaded yet" : "\(pendingFileProviderItems) changes in the Files app haven't been uploaded yet")
        }
        if pendingUnknown { out.append("CryptoMako couldn't check whether the Files app has changes waiting to upload") }
        if stagedShareImports > 0 {
            out.append(stagedShareImports == 1 ? "1 shared file hasn't been imported yet" : "\(stagedShareImports) shared files haven't been imported yet")
        }
        return out
    }
}

public struct TraceClearReport: Equatable, Sendable {
    public var removedDomains: [String] = []
    public var removedFiles: [String] = []
    public var failures: [String] = []
    public init() {}
}

public enum TraceCleaner {
    /// Temp file name prefixes written by CryptoMako (host app, File Provider, share staging).
    /// `cryptomako-enc-*.c9r` / `cryptomako-*.c9r` / `cryptomako-copy-*` are ciphertext;
    /// `cryptomako-open-*`, `cryptomako-*.out` and `cryptomako-dirid-*` hold cleartext.
    public static let tempPrefixes = ["cryptomako-", "shared."]

    /// Leftover temps younger than this may belong to a transfer in flight: keep them.
    public static let tempMinimumAge: TimeInterval = 60

    // MARK: Unsynced work

    public static func stagedShareImports(vaultID: String, includeUnassigned: Bool, locations: TraceLocations = .live) -> [URL] {
        guard let root = locations.shareInbox else { return [] }
        var dirs = [root.appendingPathComponent(vaultID, isDirectory: true)]
        if includeUnassigned { dirs.append(root) }
        var out: [URL] = []
        for dir in dirs {
            let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])) ?? []
            out += items.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        }
        return out
    }

    public static func unsyncedWork(
        profile: VaultProfile,
        includeUnassignedShares: Bool,
        appTransferActive: Bool,
        domains: any FileProviderDomainManaging,
        locations: TraceLocations = .live
    ) async -> UnsyncedWork {
        var work = UnsyncedWork()
        work.appTransferActive = appTransferActive
        work.stagedShareImports = stagedShareImports(vaultID: profile.id, includeUnassigned: includeUnassignedShares, locations: locations).count
        if let domain = profile.domainIdentifier {
            let registered = await domains.registeredDomainIdentifiers()
            if registered.contains(domain) {
                do {
                    work.pendingFileProviderItems = try await domains.pendingItemCount(domainIdentifier: domain)
                } catch {
                    work.pendingUnknown = true
                }
            }
        }
        return work
    }

    // MARK: Clear

    /// Delete this vault's local artifacts. Never touches the bucket or other vaults.
    /// `removeTemps`: only when no other vault has a transfer that could own a temp file.
    @discardableResult
    public static func clear(
        profile: VaultProfile,
        store: VaultProfilesStore,
        includeUnassignedShares: Bool,
        removeTemps: Bool,
        tempMinimumAge: TimeInterval = TraceCleaner.tempMinimumAge,
        domains: any FileProviderDomainManaging,
        locations: TraceLocations = .live,
        now: Date = Date()
    ) async -> TraceClearReport {
        var report = TraceClearReport()
        let fm = FileManager.default

        // 1) Files replica: remove the domain and delete all its data.
        var domainIDs = Set(BackupExclusion.domainIdentifiers(for: profile, store: store))
        let registered = await domains.registeredDomainIdentifiers()
        if profile.usesLegacyStorage, profile.domainIdentifier == nil {
            // Legacy vault before its identifier was recorded: only if exactly one app domain is unclaimed.
            let claimed = Set(store.profiles.compactMap(\.domainIdentifier))
            let candidates = registered.filter { $0.hasPrefix(VaultProfilesStore.domainPrefix) && !claimed.contains($0) }
            if candidates.count == 1 { domainIDs.insert(candidates[0]) }
        }
        for id in domainIDs.sorted() where registered.contains(id) {
            do {
                try await domains.removeDomainDeletingAllData(identifier: id)
                report.removedDomains.append(id)
            } catch {
                report.failures.append("Files location \(id): \(error.localizedDescription)")
            }
        }

        // 2) Change-tracking snapshots. Also any snapshot file for a domain no vault claims
        //    that matches this vault's recorded domain.
        for id in domainIDs {
            if let file = BackupExclusion.changeFile(domain: id, locations: locations), fm.fileExists(atPath: file.path) {
                remove(file, &report)
            }
        }

        // 3) Backup sync fingerprints for this vault (keys "<vaultID>/<folder>/<relative path>").
        if let url = locations.backupSyncState, let data = try? Data(contentsOf: url),
           var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           var files = json["files"] as? [String: Any] {
            let before = files.count
            files = files.filter { !$0.key.hasPrefix("\(profile.id)/") }
            if files.count != before {
                json["files"] = files
                if let out = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                    try? out.write(to: url, options: .atomic)
                    report.removedFiles.append("backup-sync-state.json (\(before - files.count) entries)")
                }
            }
        }

        // 4) Transfer status: last file name and last error text.
        if let url = locations.transferMetrics, let data = try? Data(contentsOf: url),
           var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           json["currentName"] != nil || json["lastError"] != nil {
            json["currentName"] = nil
            json["lastError"] = nil
            if let out = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                try? out.write(to: url, options: .atomic)
                report.removedFiles.append("transfer-metrics.json (file name)")
            }
        }

        // 5) Staged share imports (cleartext). Only reached when none are pending.
        for url in stagedShareImports(vaultID: profile.id, includeUnassigned: includeUnassignedShares, locations: locations) {
            remove(url, &report)
        }

        // 6) Leftover temp files (decrypted previews, ciphertext staging, dirid, key backups).
        if removeTemps {
            var roots = [locations.temporary]
            roots += [locations.caches, locations.applicationSupport, locations.documents].compactMap { $0 }
            if let group = locations.appGroup {
                roots.append(group.appendingPathComponent("tmp", isDirectory: true))
                roots.append(group.appendingPathComponent("Library/Caches", isDirectory: true))
            }
            if let docs = locations.documents {
                roots.append(docs.appendingPathComponent("Inbox", isDirectory: true))
            }
            for root in roots {
                let items = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [])) ?? []
                for url in items {
                    let name = url.lastPathComponent
                    let isInbox = root.lastPathComponent == "Inbox"
                    guard isInbox || tempPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    guard now.timeIntervalSince(modified) >= tempMinimumAge else { continue }
                    remove(url, &report)
                }
            }
        }
        return report
    }

    private static func remove(_ url: URL, _ report: inout TraceClearReport) {
        do {
            try FileManager.default.removeItem(at: url)
            report.removedFiles.append(url.lastPathComponent)
        } catch {
            report.failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    // MARK: Launch sweep

    /// Vaults with the setting on that must be cleared at launch: everything with the
    /// setting on (a fresh launch starts locked, before "Unlock when the app opens"),
    /// plus any clear deferred earlier. Run before auto-unlock.
    public static func launchSweepCandidates(store: VaultProfilesStore, pending: Set<String>) -> [VaultProfile] {
        store.profiles.filter { $0.leavesNoTracesWhenLocked || pending.contains($0.id) }
    }
}

/// Clears that were deferred because the vault had unsynced changes (persisted, so the
/// next launch retries them).
public enum PendingTraceClears {
    public static let fileName = "trace-clears-pending.json"

    public static func load(locations: TraceLocations = .live) -> Set<String> {
        guard let url = locations.pendingClears, let data = try? Data(contentsOf: url),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    public static func save(_ ids: Set<String>, locations: TraceLocations = .live) {
        guard let url = locations.pendingClears else { return }
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(ids.sorted()) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func add(_ id: String, locations: TraceLocations = .live) {
        var all = load(locations: locations)
        all.insert(id)
        save(all, locations: locations)
    }

    public static func remove(_ id: String, locations: TraceLocations = .live) {
        var all = load(locations: locations)
        all.remove(id)
        save(all, locations: locations)
    }
}

/// User-facing text, kept together so other platforms can match it. Follows the
/// Mac 1.2.10 wording (LeaveNoTraces) where it applies to iOS.
public enum LeaveNoTracesText {
    public static let settingLabel = "Leave no traces when locked"

    public static let settingHelp = """
        When this vault locks (Lock, or when CryptoMako leaves the foreground), CryptoMako waits for         changes to finish uploading, then erases what this vault left on this device: downloaded copies         in the Files app, the Files app's folder listings for this vault, cached folder listings,         temporary files, transfer history and files shared to this vault. Its caches are also kept out         of device and iCloud backups. Nothing is deleted from the bucket. \(limitsNote)         The files are deleted; iOS already encrypts the device's storage, so CryptoMako doesn't         overwrite them. This vault's connection settings and its saved secret key and password stay on         this device. While this is on, “Keep in Files after CryptoMako closes” stays off.
        """

    /// What the Lock confirmation lists.
    public static let erasedItems: [String] = [
        "Downloaded copies of this vault's files in the Files app",
        "The Files app's folder listings for this vault",
        "Cached folder listings, temporary files and transfer history",
        "Files shared to this vault that were already imported",
    ]

    /// Short "what it can't reach" note.
    public static let limitsNote = """
        Not reachable: copies already opened, shared or exported to other apps; device or iCloud         backups made while files were downloaded; swap.
        """

    public static let keepInFilesDisabledNote = "Off while “Leave no traces when locked” is on."

    public static func confirmTitle(vaultName: String) -> String {
        "Lock “\(vaultName)” and erase it from this device?"
    }

    public static let confirmMessage = "This erases:\n"
        + erasedItems.map { "• " + $0 }.joined(separator: "\n")
        + "\n\nChanges still uploading are waited for first, never dropped. Nothing is deleted from the bucket.\n\n"
        + limitsNote

    public static let confirmButton = "Lock and Erase"

    public static func pendingTitle(count: Int, vaultName: String) -> String {
        let changes = count == 1 ? "1 change" : (count > 1 ? "\(count) changes" : "Some changes")
        return "\(changes) in “\(vaultName)” haven't finished uploading"
    }

    public static let pendingMessage = "“Leave no traces when locked” erases this vault's files from this device. "
        + "Keep waiting for the uploads, or lock without erasing (the changes stay on this device and upload after you unlock)."
    public static let keepWaiting = "Keep Waiting"
    public static let lockWithoutErasing = "Lock Without Erasing"

    /// Manual Lock waits this long for uploads before asking.
    public static let uploadWait: TimeInterval = 45
}
