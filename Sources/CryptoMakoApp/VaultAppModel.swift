import Foundation
import SwiftUI
import FileProvider
import CryptoMakoS3
import CryptoMakoShared
import CryptoMakoVault

/// One vault's controller: connection, unlock/lock, browsing, transfers and backups.
/// `VaultListModel` owns one per `VaultProfile` (macOS 1.2.x multi-vault parity).
@MainActor
final class VaultAppModel: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case locked
        case unlocking
        case browsing
        case error(String)
    }

    /// The vault this controller serves (non-secret; persisted in vaults.json).
    @Published private(set) var profile: VaultProfile
    @Published var settings: VaultSettings
    @Published var secretKey: String = ""
    @Published var password: String = ""
    @Published var phase: Phase = .locked
    @Published var nodes: [VaultNode] = []
    @Published var pathStack: [(name: String, dirId: String)] = [] {
        didSet { pollSchedule.folderOpened() }
    }
    @Published var statusMessage: String = ""
    @Published var previewText: String?
    @Published var previewTitle: String?
    @Published var isBusy = false
    @Published var lastError: String?

    // M4 backup progress
    @Published var backupActive = false
    @Published var backupDone = 0
    @Published var backupTotal = 0
    @Published var backupCurrentName = ""
    @Published var backupSkipped = 0
    /// Files left alone because they haven't changed since the last upload (BackupSyncState).
    @Published var backupUnchanged = 0
    /// Vault ciphertext files removed in Sync mode (always 0 in Backup mode).
    @Published var backupDeleted = 0
    /// Backup sources whose destination is this vault (kept current by `VaultListModel`).
    @Published var backupSources: [BackupSource] = []
    /// Soft-warn banner after adding a nested/overlapping source.
    @Published var backupOverlapWarning: String?
    /// Shared prefs transfer mode (key `backupTransferMode`).
    @Published var backupTransferMode: AppPreferences.BackupTransferMode = AppPreferences.load().backupTransferMode

    /// M2+: light writes are enabled; success only after remote put/delete.
    let writesEnabled = true

    private var session: VaultSession?
    private var registeredDomainID: String?
    private weak var list: VaultListModel?

    nonisolated var id: String { profileID }
    private let profileID: String
    private var backupTask: Task<Void, Never>?
    private let remoteProbe = RemoteChangeProbe()
    private var probing = false
    private(set) var pollSchedule = RemotePollSchedule()

    var currentDirId: String {
        pathStack.last?.dirId ?? ""
    }

    var currentPathLabel: String {
        if pathStack.isEmpty { return "/" }
        return "/" + pathStack.map(\.name).joined(separator: "/")
    }

    var isUnlocked: Bool {
        if case .browsing = phase { return true }
        return false
    }

    init(profile: VaultProfile, list: VaultListModel?) {
        self.profile = profile
        self.profileID = profile.id
        self.list = list
        settings = profile.settings
        if let secret = try? CredentialStore.readSharedOrLocal(account: profile.secretKeyAccount) {
            secretKey = secret
        }
        if let pw = try? CredentialStore.readSharedOrLocal(account: profile.passwordAccount) {
            password = pw
        }
    }

    /// Persist connection fields (vaults.json) and secrets (Keychain, this vault's accounts).
    func saveConnection() {
        do {
            settings.normalizeForSave()
            var updated = profile
            updated.settings = settings
            try list?.persist(updated)
            profile = updated
            if !secretKey.isEmpty {
                try CredentialStore.saveSharedOrLocal(secretKey, account: profile.secretKeyAccount)
            }
            if !password.isEmpty {
                try CredentialStore.saveSharedOrLocal(password, account: profile.passwordAccount)
            }
            statusMessage = "Connection saved. The secret access key and password are in the Keychain."
        } catch {
            statusMessage = "Save failed: \(error.localizedDescription)"
            lastError = error.localizedDescription
        }
    }

    /// Rename (vault list + Files location name). Re-registers the Files location when unlocked.
    func rename(to rawName: String) async -> String? {
        let others = list?.names(except: profile.id) ?? []
        if let problem = VaultDisplayName.problem(rawName, others: others) {
            return problem.description
        }
        var updated = profile
        updated.name = VaultDisplayName.normalize(rawName)
        do {
            try list?.persist(updated)
        } catch {
            return error.localizedDescription
        }
        profile = updated
        if isUnlocked, updated.finderName == nil {
            // Files name follows the vault name: update it in place (same identifier).
            await registerFileProviderDomainIfNeeded(refreshOnly: true)
        }
        return nil
    }

    /// Files location name (finderName). Empty = default "CryptoMako - <vault name>".
    /// Display only: the domain identifier cryptomako.ios.<jti> never changes.
    func setFilesName(_ raw: String) async -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var updated = profile
        updated.finderName = trimmed.isEmpty ? nil : trimmed
        if !trimmed.isEmpty, let problem = FilesLocationName.problem(trimmed, others: list?.filesNames(except: profile.id) ?? []) {
            return problem
        }
        do {
            try list?.persist(updated)
        } catch {
            return error.localizedDescription
        }
        profile = updated
        if isUnlocked {
            await registerFileProviderDomainIfNeeded(refreshOnly: true)
        }
        return nil
    }

    /// "Keep in Files after CryptoMako closes" (default on).
    func setKeepInFiles(_ on: Bool) {
        var updated = profile
        updated.keepInFilesWhenAppCloses = on
        do {
            try list?.persist(updated)
            profile = updated
        } catch {
            lastError = error.localizedDescription
            statusMessage = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// "Leave no traces when locked" (default off). Turning it on also stores
    /// "Keep in Files after CryptoMako closes" = off.
    func setLeaveNoTraces(_ on: Bool) {
        var updated = profile
        updated.leaveNoTracesWhenLocked = on
        if on { updated.keepInFilesWhenAppCloses = false }
        do {
            try list?.persist(updated)
            profile = updated
            BackupExclusion.applyForNoTracesVaults(store: list?.store)
        } catch {
            lastError = error.localizedDescription
            statusMessage = "Couldn't save: \(error.localizedDescription)"
        }
    }

    // MARK: - Leave no traces when locked

    enum TraceClearOutcome: Equatable {
        /// Setting off: nothing extra to do.
        case notApplicable
        case cleared
        /// Unsynced changes: locked in the app, local copies kept until the changes are saved.
        case deferred(UnsyncedWork)
    }

    var leavesNoTraces: Bool { profile.leavesNoTracesWhenLocked }

    private var appTransferActive: Bool { isBusy || backupActive }

    /// Unsynced local work for this vault (share imports waiting, Files uploads pending,
    /// an app transfer running).
    func unsyncedWork() async -> UnsyncedWork {
        let domains = list?.traceDomains ?? SystemFileProviderDomains()
        return await TraceCleaner.unsyncedWork(
            profile: profile,
            includeUnassignedShares: list?.activeVault?.id == profile.id,
            appTransferActive: appTransferActive,
            domains: domains
        )
    }

    /// Clear this vault's local artifacts if nothing unsynced would be lost.
    @discardableResult
    func clearTracesIfSafe(launch: Bool = false) async -> TraceClearOutcome {
        let pending = PendingTraceClears.load()
        guard leavesNoTraces || pending.contains(profile.id) else { return .notApplicable }
        let work = await unsyncedWork()
        guard work.isEmpty else {
            PendingTraceClears.add(profile.id)
            var message = "Locked. Local copies of this vault stay on this device until its unsynced changes are saved: \(work.reasons.joined(separator: "; "))."
            if work.stagedShareImports > 0 {
                message += " Shared files are imported the next time you unlock this vault."
            }
            statusMessage = message
            list?.noteDeferredClear(vaultName: profile.name, reasons: work.reasons)
            return .deferred(work)
        }
        let othersBusy = list?.vaults.contains { $0.id != profile.id && ($0.isBusy || $0.backupActive) } ?? false
        let domains = list?.traceDomains ?? SystemFileProviderDomains()
        let report = await TraceCleaner.clear(
            profile: profile,
            store: list?.store ?? VaultProfilesStore(profiles: [profile]),
            includeUnassignedShares: list?.activeVault?.id == profile.id,
            removeTemps: !othersBusy && !appTransferActive,
            tempMinimumAge: launch ? 0 : TraceCleaner.tempMinimumAge,
            domains: domains
        )
        await removeFileProviderDomains()
        PendingTraceClears.remove(profile.id)
        if report.failures.isEmpty {
            statusMessage = "Locked. Local copies of this vault were deleted from this device."
        } else {
            statusMessage = "Locked. Some local copies couldn't be deleted: \(report.failures.joined(separator: "; "))"
            PendingTraceClears.add(profile.id)
        }
        return .cleared
    }

    /// "Unlock when the app opens" (per-vault auto-connect; stored as `autoReconnect`).
    func setUnlockOnLaunch(_ on: Bool) {
        settings.autoReconnect = on
        var updated = profile
        updated.settings.autoReconnect = on
        do {
            try list?.persist(updated)
            profile = updated
        } catch {
            lastError = error.localizedDescription
            statusMessage = "Couldn't save: \(error.localizedDescription)"
        }
    }

    /// Hand over a session that Add Vault / Create New Vault already unlocked.
    func adopt(session: VaultSession) async {
        self.session = session
        pathStack = []
        phase = .browsing
        AppUnlockMarker.markUnlocked(vaultID: profile.id)
        remoteProbe.reset()
        pollSchedule.reset()
        do {
            try await reloadListing()
            statusMessage = "Unlocked."
        } catch {
            statusMessage = S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket)
            lastError = statusMessage
        }
        await registerFileProviderDomainIfNeeded()
        await signalFileProviderRefresh()
        await pollRemoteChanges()
    }

    /// Update the profile copy after the list changed it (e.g. domain adoption).
    func refreshProfile(_ updated: VaultProfile) {
        guard updated.id == profile.id else { return }
        profile = updated
    }

    func unlock() async {
        // A postponed erase (automatic lock with unsynced changes, or "Lock Without
        // Erasing"): erase now if the changes are saved, before the vault unlocks again.
        if !isUnlocked, PendingTraceClears.load().contains(profile.id) {
            await retryDeferredClear()
        }
        phase = .unlocking
        statusMessage = "Unlocking…"
        previewText = nil
        lastError = nil
        do {
            let store = try makeStore()
            let location = try makeLocation()
            let session = try await VaultSession.unlock(
                location: location,
                passphrase: password,
                store: store
            )
            // Duplicate-vault guard: the same vault (same jti) must not be served twice.
            let domainID = session.config.jti.flatMap { $0.isEmpty ? nil : AppIdentifiers.domainIdentifier(jti: $0) }
            if let domainID, let other = list?.store.owner(ofDomainIdentifier: domainID, except: profile.id) {
                throw VaultListError.duplicate(other.name)
            }
            if !settings.isLocal, let domainID, profile.domainIdentifier != domainID {
                var updated = profile
                updated.domainIdentifier = domainID
                try list?.persist(updated)
                profile = updated
            }
            self.session = session
            pathStack = []
            try await reloadListing()
            saveConnection()
            phase = .browsing
            statusMessage = "Unlocked."
            AppUnlockMarker.markUnlocked(vaultID: profile.id)
            remoteProbe.reset()
            pollSchedule.reset()
            list?.noteActive(profile.id)
            await registerFileProviderDomainIfNeeded()
            await signalFileProviderRefresh()
            await pollRemoteChanges()
            _ = ShareInbox.purgeStale()
            await importShareInbox(includeUnassigned: true)
        } catch {
            session = nil
            nodes = []
            let message = S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket)
            phase = .error(message)
            statusMessage = message
            lastError = message
        }
    }

    /// Product Lock (Platforms): cancel on-device backup first, then unregister this
    /// vault's Files File Provider domain (other vaults are untouched). iOS has no
    /// File Provider "disconnect", so Lock always removes the Files location, which is
    /// macOS 1.2.3's "Remove from Mac when locked" behaviour: iOS deletes this vault's
    /// downloaded copies and listing. Files writes upload before they report success,
    /// so nothing is waiting to upload. Does **not** wipe Keychain passphrase/S3 secret
    /// or VaultSettings (Forget credentials is a separate, deferred control).
    func lock() async {
        // 1) Cancel backup first (Mac PR #5 spirit: sync/cancel before unmount).
        cancelOnDeviceBackup(userMessage: nil)
        // 2) Drop in-process session (masterkey) + browse UI.
        session = nil
        nodes = []
        pathStack = []
        previewText = nil
        previewTitle = nil
        phase = .locked
        statusMessage = "Locking…"
        AppUnlockMarker.clear(vaultID: profile.id)
        remoteProbe.reset()
        pollSchedule.reset()
        // 3) Scrub open/preview temps (secrets stay in Keychain).
        Self.scrubOpenTemps()
        // 4) Unregister Files domain and await so Lock is durable before return.
        //    "Leave no traces" checks for unsynced Files changes first and then removes
        //    the domain with .removeAll (clearTracesIfSafe), so skip the plain removal.
        if !leavesNoTraces {
            await removeFileProviderDomains()
        }
        statusMessage = "Locked."
        if leavesNoTraces {
            await clearTracesIfSafe()
        }
    }

    /// Count of this vault's changes not yet uploaded (0 = nothing pending).
    func pendingChangeCount() async -> Int {
        let work = await unsyncedWork()
        var n = work.pendingFileProviderItems + work.stagedShareImports
        if work.appTransferActive || work.pendingUnknown { n = max(n, 1) }
        return n
    }

    /// Manual Lock: wait up to 45 s for uploads to finish. True when nothing is pending.
    func waitForUploads(timeout: TimeInterval = LeaveNoTracesText.uploadWait) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if await pendingChangeCount() == 0 { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// "Lock Without Erasing": lock this vault in the app but keep its local copies
    /// (unsynced changes stay on this device and upload after the next unlock). The
    /// erase is retried at the next launch or unlock.
    func lockWithoutErasing() async {
        // A running backup keeps going: its files still upload, and the postponed erase
        // waits for it.
        session = nil
        nodes = []
        pathStack = []
        previewText = nil
        previewTitle = nil
        phase = .locked
        AppUnlockMarker.clear(vaultID: profile.id)
        PendingTraceClears.add(profile.id)
        statusMessage = "Locked without erasing. This vault's local copies stay on this device; unsynced changes upload after you unlock. CryptoMako erases them at the next launch or unlock once they're saved."
    }

    /// Automatic lock for a vault with "Leave no traces when locked" (the app left the
    /// foreground). The pre-setting is the consent: no dialog. A transfer still running
    /// finishes first; the clear waits for it.
    func lockAutomaticallyForNoTraces() async {
        guard leavesNoTraces, isUnlocked else { return }
        if backupActive || isBusy {
            session = nil
            nodes = []
            pathStack = []
            previewText = nil
            previewTitle = nil
            phase = .locked
            AppUnlockMarker.clear(vaultID: profile.id)
            PendingTraceClears.add(profile.id)
            statusMessage = "Locked. Local copies of this vault are deleted once the running upload or backup finishes."
            list?.noteDeferredClear(vaultName: profile.name, reasons: ["an upload or backup is still running"])
            return
        }
        await lock()
    }

    /// Retry a deferred clear (transfer finished, app back in foreground, launch).
    func retryDeferredClear(launch: Bool = false) async {
        guard PendingTraceClears.load().contains(profile.id), !isUnlocked else { return }
        if !leavesNoTraces {
            PendingTraceClears.remove(profile.id)
            return
        }
        await clearTracesIfSafe(launch: launch)
    }

    /// Shared cancel path for Lock and the Backup UI button. Keychain untouched.
    private func cancelOnDeviceBackup(userMessage: String?) {
        backupTask?.cancel()
        backupTask = nil
        backupActive = false
        backupCurrentName = ""
        backupDone = 0
        backupTotal = 0
        backupDeleted = 0
        if let userMessage {
            statusMessage = userMessage
        }
    }

    func enterDirectory(_ node: VaultNode) async {
        guard node.kind == .directory, let dirId = node.dirId else { return }
        pathStack.append((node.cleartextName, dirId))
        do {
            try await reloadListing()
        } catch {
            statusMessage = error.localizedDescription
            lastError = error.localizedDescription
            _ = pathStack.popLast()
        }
    }

    func goUp() async {
        guard !pathStack.isEmpty else { return }
        _ = pathStack.popLast()
        do {
            try await reloadListing()
        } catch {
            statusMessage = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    func openFile(_ node: VaultNode) async {
        guard let session, node.kind == .file else { return }
        statusMessage = "Decrypting \(node.cleartextName)…"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("cryptomako-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dest) }
        do {
            try await session.fetch(node: node, to: dest)
            // Cleartext on disk only for this read, readable only while the device is unlocked.
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dest.path)
            // Prefer in-memory text preview; never leave cleartext on disk or show temp paths.
            if let text = try? String(contentsOf: dest, encoding: .utf8), text.utf8.count < 512_000 {
                previewTitle = node.cleartextName
                previewText = text
                statusMessage = "Opened \(node.cleartextName)"
            } else {
                previewTitle = node.cleartextName
                previewText = "No preview for this file. Open it from the Files app."
                statusMessage = "Opened \(node.cleartextName)."
            }
        } catch {
            statusMessage = error.localizedDescription
            lastError = error.localizedDescription
        }
    }

    // MARK: - M2 Writes (fail-closed)

    func createFolder(named rawName: String) async {
        guard writesEnabled, let session else { return }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            statusMessage = "Enter a folder name."
            return
        }
        isBusy = true
        statusMessage = "Creating folder \(name)…"
        defer { isBusy = false }
        do {
            _ = try await session.createDirectory(parentDirId: currentDirId, cleartextName: name)
            try await reloadListing()
            await signalFileProviderRefresh()
            statusMessage = "Created folder \(name)."
            lastError = nil
        } catch {
            statusMessage = "Create folder failed: \(error.localizedDescription)"
            lastError = error.localizedDescription
        }
    }

    func uploadFiles(from urls: [URL]) async {
        guard writesEnabled, let session else { return }
        guard !urls.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        var ok = 0
        var failed: [String] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let picked = url.lastPathComponent
            statusMessage = "Uploading \(picked)…"
            do {
                // Never replace an existing file: "name 2.ext" like Files does.
                let name = try await session.availableName(picked, in: currentDirId)
                _ = try await session.createOrOverwriteFile(
                    parentDirId: currentDirId,
                    cleartextName: name,
                    contentsURL: url,
                    condition: .ifNoneMatch
                )
                ok += 1
            } catch {
                failed.append("\(picked): \(S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket))")
            }
        }
        do {
            try await reloadListing()
            await signalFileProviderRefresh()
        } catch {
            failed.append(error.localizedDescription)
        }
        if failed.isEmpty {
            statusMessage = ok == 1 ? "Uploaded 1 file." : "Uploaded \(ok) files."
            lastError = nil
        } else {
            let msg = "Uploaded \(ok). Failed: \(failed.joined(separator: "; "))"
            statusMessage = msg
            lastError = msg
        }
    }

    /// True when deleting "node" would remove it from the bucket: it's inside
    /// "CryptoMako Trash", or it's the trash folder itself.
    func deleteIsPermanent(_ node: VaultNode) async -> Bool {
        guard let session else { return false }
        return (try? await session.isInVaultTrash(node)) ?? false
    }

    /// Delete: moves the item into "CryptoMako Trash" at the vault root, unless it's
    /// already in the trash (or is the trash folder), in which case it's deleted for good.
    func deleteNode(_ node: VaultNode) async {
        guard writesEnabled, let session else { return }
        isBusy = true
        statusMessage = "Deleting \(node.cleartextName)…"
        defer { isBusy = false }
        do {
            let outcome = try await session.trashOrDelete(node)
            try await reloadListing()
            await signalFileProviderRefresh()
            switch outcome {
            case .movedToTrash:
                statusMessage = "Moved \(node.cleartextName) to \(VaultSession.trashFolderName)."
            case .deletedPermanently:
                statusMessage = "Deleted \(node.cleartextName) permanently."
            }
            lastError = nil
        } catch {
            statusMessage = "Delete failed: \(error.localizedDescription)"
            lastError = error.localizedDescription
        }
    }

    /// "Empty Trash": permanently deletes everything inside "CryptoMako Trash".
    func emptyTrash() async {
        guard writesEnabled, let session else { return }
        isBusy = true
        statusMessage = "Emptying \(VaultSession.trashFolderName)…"
        defer { isBusy = false }
        do {
            let count = try await session.emptyVaultTrash()
            // If we were browsing inside the trash, go back to the root: its subfolders are gone.
            if let trashId = try? await session.vaultTrashId(), pathStack.contains(where: { $0.dirId == trashId }) {
                pathStack = []
            }
            try await reloadListing()
            await signalFileProviderRefresh()
            statusMessage = count == 0 ? "\(VaultSession.trashFolderName) is empty."
                : count == 1 ? "Deleted 1 item from \(VaultSession.trashFolderName) permanently."
                : "Deleted \(count) items from \(VaultSession.trashFolderName) permanently."
            lastError = nil
        } catch {
            statusMessage = "Couldn't empty the trash: \(error.localizedDescription)"
            lastError = error.localizedDescription
        }
    }

    // MARK: - M3 Share inbox

    /// Imports files shared to this vault (and, for the vault opened last, files from
    /// older builds that weren't assigned to a vault) into the current folder.
    func importShareInbox(includeUnassigned: Bool = false) async {
        guard writesEnabled, let session else { return }
        var staged = ShareInbox.listStaged(vaultID: profile.id)
        if includeUnassigned { staged += ShareInbox.listStaged(vaultID: nil) }
        guard !staged.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        var ok = 0
        for url in staged {
            let display = Self.displayNameFromStaged(url)
            statusMessage = "Importing \(display)…"
            do {
                let name = try await session.availableName(display, in: currentDirId)
                _ = try await session.createOrOverwriteFile(
                    parentDirId: currentDirId,
                    cleartextName: name,
                    contentsURL: url,
                    condition: .ifNoneMatch
                )
                ShareInbox.remove(url)
                ok += 1
            } catch {
                statusMessage = "Couldn't import \(display): \(S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket))"
                lastError = statusMessage
            }
        }
        if ok > 0 {
            do { try await reloadListing() } catch {
                lastError = error.localizedDescription
            }
            await signalFileProviderRefresh()
            statusMessage = ok == 1 ? "Imported 1 shared file into \(currentPathLabel)." : "Imported \(ok) shared files into \(currentPathLabel)."
        }
    }

    /// Staged files are "<UUID>-<name>". (The UUID itself contains dashes.)
    static func displayNameFromStaged(_ url: URL) -> String {
        let base = url.lastPathComponent
        if base.count > 37, UUID(uuidString: String(base.prefix(36))) != nil, base[base.index(base.startIndex, offsetBy: 36)] == "-" {
            return String(base.dropFirst(37))
        }
        return base
    }

    // MARK: - M4 On-device backup / Sync

    func cancelBackup() {
        cancelOnDeviceBackup(userMessage: "\(backupVerb) cancelled.")
    }

    /// Persist transfer mode (shared key `backupTransferMode`).
    func setBackupTransferMode(_ mode: AppPreferences.BackupTransferMode) {
        backupTransferMode = mode
        var prefs = AppPreferences.load()
        prefs.backupTransferMode = mode
        try? prefs.save()
    }

    private var backupVerb: String {
        backupTransferMode == .sync ? "Sync" : "Backup"
    }

    private var backupVerbing: String {
        backupTransferMode == .sync ? "Syncing" : "Backing up"
    }

    /// Soft-warn on nested overlap; still adds. Creates a security-scoped bookmark when possible.
    @discardableResult
    func addBackupSource(from rootURL: URL) -> String? {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        let path = rootURL.path
        var bookmark: Data?
        do {
            bookmark = try rootURL.bookmarkData(
                options: [.minimalBookmark],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            bookmark = nil
        }
        var store = BackupSourcesStore.load()
        let result = store.addSource(
            path: path,
            displayName: rootURL.lastPathComponent,
            bookmarkData: bookmark,
            destinationVaultID: profile.id
        )
        try? store.save()
        list?.reloadBackupSources()
        backupOverlapWarning = result.softWarn
        return result.softWarn
    }

    func removeBackupSource(id: String) {
        var store = BackupSourcesStore.load()
        store.removeSource(id: id)
        try? store.save()
        list?.reloadBackupSources()
        if let msg = BackupPathOverlap.overlapErrorMessage(backupSources) {
            backupOverlapWarning = "Overlap remains: " + msg
        } else {
            backupOverlapWarning = nil
        }
    }

    /// Pick a folder → persist as source (soft-warn) → run Backup or Sync for that folder.
    func backupFolder(at rootURL: URL) {
        guard writesEnabled, session != nil else { return }
        _ = addBackupSource(from: rootURL)

        // Hard-fail Sync when any persisted sources overlap (Platforms consensus).
        if backupTransferMode == .sync {
            do {
                try BackupPathOverlap.throwIfOverlapping(backupSources)
            } catch {
                backupActive = false
                statusMessage = error.localizedDescription
                lastError = error.localizedDescription
                return
            }
        }

        backupTask?.cancel()
        backupActive = true
        backupDone = 0
        backupTotal = 0
        backupSkipped = 0
        backupUnchanged = 0
        backupDeleted = 0
        backupCurrentName = ""
        statusMessage = "Scanning \(rootURL.lastPathComponent)…"

        backupTask = Task { [weak self] in
            guard let self else { return }
            let accessed = rootURL.startAccessingSecurityScopedResource()
            defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
            do {
                let sourceID = BackupSourcesStore.load().source(matchingPath: rootURL.path, destinationVaultID: self.profile.id)?.id
                try await self.runBackup(from: rootURL, sourceID: sourceID)
            } catch is CancellationError {
                await MainActor.run {
                    self.backupActive = false
                    self.statusMessage = "\(self.backupVerb) cancelled."
                }
            } catch {
                await MainActor.run {
                    self.backupActive = false
                    self.statusMessage = "\(self.backupVerb) failed: \(error.localizedDescription)"
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    /// Run Backup/Sync for every persisted source (resolving bookmarks when present).
    func backupAllSources() {
        guard writesEnabled, session != nil else { return }
        guard !backupSources.isEmpty else {
            statusMessage = "Add a folder to back up first."
            return
        }
        if backupTransferMode == .sync {
            do {
                try BackupPathOverlap.throwIfOverlapping(backupSources)
            } catch {
                statusMessage = error.localizedDescription
                lastError = error.localizedDescription
                return
            }
        }

        let sources = backupSources
        backupTask?.cancel()
        backupActive = true
        backupDone = 0
        backupTotal = 0
        backupSkipped = 0
        backupUnchanged = 0
        backupDeleted = 0
        backupCurrentName = ""
        statusMessage = sources.count == 1 ? "\(backupVerbing) 1 folder…" : "\(backupVerbing) \(sources.count) folders…"

        backupTask = Task { [weak self] in
            guard let self else { return }
            do {
                var failedFiles = 0
                var failedSources: [String] = []
                for source in sources {
                    try Task.checkCancellation()
                    let url = try self.resolveSourceURL(source)
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let ledger = try await self.runBackup(
                        from: url,
                        folderNameOverride: source.displayName,
                        sourceID: source.id
                    )
                    if !ledger.isEmpty {
                        failedFiles += ledger.failures.count
                        failedSources.append(source.displayName)
                    }
                }
                if failedFiles > 0, sources.count > 1 {
                    await MainActor.run {
                        let msg = "\(self.backupVerb) finished with \(failedFiles) failed file(s) in: \(failedSources.joined(separator: ", ")). Run again to retry them."
                        self.statusMessage = msg
                        self.lastError = msg
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.backupActive = false
                    self.statusMessage = "\(self.backupVerb) cancelled."
                }
            } catch {
                await MainActor.run {
                    self.backupActive = false
                    self.statusMessage = "\(self.backupVerb) failed: \(error.localizedDescription)"
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    private func resolveSourceURL(_ source: BackupSource) throws -> URL {
        if let data = source.bookmarkData {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            return url
        }
        return URL(fileURLWithPath: source.path, isDirectory: true)
    }

    /// Backup/Sync one source. Per-file network failures (after S3 PUT retries) are isolated:
    /// siblings keep uploading and the failures come back in the ledger. Auth / vault / crypto
    /// errors and cancellation still throw (fail closed). Stamps `lastFullSyncAt` on a clean run.
    @discardableResult
    private func runBackup(
        from rootURL: URL,
        folderNameOverride: String? = nil,
        sourceID: String? = nil
    ) async throws -> BackupPutFailureLedger {
        var ledger = BackupPutFailureLedger()
        guard let session else { return ledger }
        let excludes = BackupSyncExcludesStore.load()
        let mode = backupTransferMode
        let folderName: String = {
            if let override = folderNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
               !override.isEmpty
            {
                return override
            }
            let name = rootURL.lastPathComponent
            return name.isEmpty ? "Backup" : name
        }()
        let vaultRoot = "Backups/\(folderName)"

        // Collect files first for progress total (+ Sync orphan set).
        var files: [(relative: String, url: URL)] = []
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isHiddenKey],
            options: [.skipsPackageDescendants]
        ) else {
            throw UnlockError.missingLocalPath
        }

        while let item = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            let rel = item.path.replacingOccurrences(of: rootURL.path, with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if values.isDirectory == true {
                if excludes.shouldSkipDirectory(named: item.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            if excludes.shouldSkipRelativePath(rel) || excludes.shouldSkipFile(named: item.lastPathComponent) {
                backupSkipped += 1
                continue
            }
            files.append((rel, item))
            backupTotal = files.count
            backupCurrentName = rel
        }

        backupTotal = files.count
        let localEligible = Set(files.map(\.relative))

        // Put/update every eligible local file (Backup and Sync).
        let rootDirId = try await session.ensureDirectoryPath(vaultRoot)
        var dirCache: [String: String] = ["": rootDirId]
        // Skip files unchanged since their last upload, but only when the vault still
        // has them (one listing per folder), so a file deleted remotely is uploaded again.
        var syncState = BackupSyncState.load()
        let stateFolder = "\(profile.id)/\(vaultRoot)"
        // Existing vault files per folder (one listing each, no per-subfolder GETs), so
        // an update writes to the key the file is stored under (padded or not).
        var remoteFiles: [String: [String: VaultNode]] = [:]
        var sinceSave = 0
        defer { syncState.save() }

        if files.isEmpty && mode == .backup {
            backupActive = false
            statusMessage = "Nothing to back up: the folder is empty or everything in it is excluded."
            stampFullSync(sourceID: sourceID)
            return ledger
        }

        for (index, entry) in files.enumerated() {
            try Task.checkCancellation()
            backupCurrentName = entry.relative
            backupDone = index
            statusMessage = "\(backupVerbing) \(index + 1) of \(max(files.count, 1)): \(entry.relative)"

            let parentRel = (entry.relative as NSString).deletingLastPathComponent
            let parentKey = parentRel == "." ? "" : parentRel
            do {
                let parentDirId: String
                if let cached = dirCache[parentKey] {
                    parentDirId = cached
                } else {
                    let path = parentKey.isEmpty ? vaultRoot : "\(vaultRoot)/\(parentKey)"
                    parentDirId = try await session.ensureDirectoryPath(path)
                    dirCache[parentKey] = parentDirId
                }

                let name = (entry.relative as NSString).lastPathComponent
                let values = try? entry.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = Int64(values?.fileSize ?? -1)
                let modified = values?.contentModificationDate ?? Date.distantPast
                let stateKey = BackupSyncState.key(vaultFolder: stateFolder, relativePath: entry.relative)
                if remoteFiles[parentDirId] == nil {
                    let nodes = try await session.listFileNodes(dirId: parentDirId)
                    remoteFiles[parentDirId] = Dictionary(nodes.map { ($0.cleartextName, $0) }, uniquingKeysWith: { first, _ in first })
                }
                let existing = remoteFiles[parentDirId]?[name]
                if existing != nil, let known = syncState.files[stateKey], known.matches(size: size, contentModification: modified) {
                    backupUnchanged += 1
                    backupDone = index + 1
                    continue
                }
                _ = try await session.createOrOverwriteFile(
                    parentDirId: parentDirId,
                    cleartextName: name,
                    contentsURL: entry.url,
                    replacing: existing
                )
                syncState.files[stateKey] = BackupFileFingerprint(size: size, contentModification: modified)
                sinceSave += 1
                if sinceSave >= 50 { syncState.save(); sinceSave = 0 }
                ledger.noteSuccess()
            } catch {
                // Network/5xx after S3 retries → record and keep going with siblings.
                // Auth (401/403, signature), vault crypto/masterkey, cancel → rethrows (fail closed).
                try ledger.absorb(error, relativePath: entry.relative)
            }
            backupDone = index + 1
        }

        // Sync mode: delete vault ciphertext orphans under this source's Backups/<folder>/ only.
        // Never deletes the local/security-scoped source. Fail-closed on remote delete errors.
        if mode == .sync {
            statusMessage = "Removing files from \(vaultRoot)/ that are no longer on this device…"
            let deleted = try await pruneVaultOrphans(
                session: session,
                rootDirId: rootDirId,
                localFiles: localEligible
            )
            backupDeleted += deleted
            // Forget fingerprints of files that are gone locally.
            let prefix = stateFolder + "/"
            for key in syncState.files.keys where key.hasPrefix(prefix) && !localEligible.contains(String(key.dropFirst(prefix.count))) {
                syncState.files[key] = nil
            }
        }

        try await reloadListing()
        await signalFileProviderRefresh()
        backupActive = false
        let uploaded = max(backupDone - ledger.failures.count - backupUnchanged, 0)
        if mode == .sync {
            statusMessage = "Sync done: \(uploaded) uploaded, \(backupUnchanged) unchanged, \(backupSkipped) excluded, \(backupDeleted) removed from the vault."
        } else {
            statusMessage = "Backup done: \(uploaded) uploaded, \(backupUnchanged) unchanged, \(backupSkipped) excluded."
        }
        if ledger.isEmpty {
            lastError = nil
            stampFullSync(sourceID: sourceID)
        } else {
            let summary = ledger.summary()
            statusMessage += " " + summary
            lastError = summary
        }
        return ledger
    }

    /// Mac #44 parity: per-source tick after a clean full run (never on cancel/fail/partial).
    private func stampFullSync(sourceID: String?) {
        guard let sourceID else { return }
        var store = BackupSourcesStore.load()
        guard store.markFullSync(id: sourceID) else { return }
        try? store.save()
        list?.reloadBackupSources()
    }

    /// Sync-only: walk vault folder tree and delete ciphertext missing from `localFiles`.
    /// Never touches the on-device source tree.
    private func pruneVaultOrphans(
        session: VaultSession,
        rootDirId: String,
        localFiles: Set<String>
    ) async throws -> Int {
        func prune(dirId: String, relPrefix: String) async throws -> Int {
            try Task.checkCancellation()
            let children = try await session.list(dirId: dirId)
            var deleted = 0
            for child in children {
                try Task.checkCancellation()
                let childRel = relPrefix.isEmpty
                    ? child.cleartextName
                    : relPrefix + "/" + child.cleartextName
                backupCurrentName = childRel
                switch child.kind {
                case .file, .symlink:
                    if BackupOrphanPrune.isOrphanFile(relPath: childRel, localFiles: localFiles) {
                        // Remote ObjectStore ciphertext delete only — never local source.
                        try await session.deleteFile(node: child)
                        deleted += 1
                    }
                case .directory:
                    guard let childDirId = child.dirId else { continue }
                    if !BackupOrphanPrune.hasLocalUnder(relDir: childRel, localFiles: localFiles) {
                        try await session.deleteDirectory(node: child, recursive: true)
                        deleted += 1
                    } else {
                        deleted += try await prune(dirId: childDirId, relPrefix: childRel)
                    }
                }
            }
            return deleted
        }

        return try await prune(dirId: rootDirId, relPrefix: "")
    }

    // MARK: - File Provider domain (M3)

    private var fileProviderDomain: NSFileProviderDomain? {
        guard let id = registeredDomainID ?? profile.domainIdentifier else { return nil }
        return NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(id),
            displayName: profile.filesName
        )
    }

    /// One File Provider domain per vault: cryptomako.ios.<jti>, shown under profile.filesName.
    /// refreshOnly updates the name of the existing location in place (no removal, so
    /// downloaded copies stay).
    private func registerFileProviderDomainIfNeeded(refreshOnly: Bool = false) async {
        // Files location is for remote S3 vaults; local fixtures stay in-app only.
        guard !settings.isLocal, let jti = session?.config.jti, !jti.isEmpty else { return }
        let id = AppIdentifiers.domainIdentifier(jti: jti)
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(id),
            displayName: profile.filesName
        )
        if refreshOnly {
            do {
                try await NSFileProviderManager.add(domain)
                registeredDomainID = id
            } catch {
                statusMessage = "Couldn't rename the Files location: \(error.localizedDescription)"
            }
            return
        }
        do {
            let existing = (try? await NSFileProviderManager.domains()) ?? []
            let claimed = Set(list?.store.profiles.compactMap(\.domainIdentifier) ?? [])
            // Re-add our own domain fresh; drop orphans no vault claims. Never touch other vaults.
            let removable = Set(FilesDomainPlan.toRemoveBeforeAdding(
                ownID: id, registered: existing.map(\.identifier.rawValue), claimed: claimed
            ))
            for d in existing where removable.contains(d.identifier.rawValue) {
                try? await NSFileProviderManager.remove(d)
            }
            try await NSFileProviderManager.add(domain)
            registeredDomainID = id
            statusMessage += " It's in the Files app as “\(profile.filesName)”."
        } catch {
            // Non-fatal: unlock still succeeds; Files may need a device build + provisioning.
            statusMessage += " Couldn't add it to the Files app: \(error.localizedDescription)"
        }
    }

    /// Remove only this vault's Files location.
    func removeFileProviderDomains() async {
        let mine = Set([registeredDomainID, profile.domainIdentifier].compactMap { $0 })
        let existing = (try? await NSFileProviderManager.domains()) ?? []
        for d in existing where mine.contains(d.identifier.rawValue) {
            try? await NSFileProviderManager.remove(d)
        }
        registeredDomainID = nil
    }

    // MARK: - Remote change pickup (another device wrote to the bucket)

    /// App came to the foreground: ask Files to re-check what it has (working set +
    /// root). The extension diffs against its stored snapshots, so this is cheap
    /// when nothing changed.
    func refreshFilesFromRemote() async {
        guard isUnlocked else { return }
        await signalFileProviderRefresh()
    }

    /// One remote check (RemotePollSchedule decides when): one LIST per open folder and
    /// per folder Files has listed, plus the vault identity. Signals Files and refreshes
    /// the in-app listing only when something actually differs. Skipped when the last
    /// check was under 15 s ago.
    func pollRemoteChanges() async {
        guard isUnlocked, !probing, !settings.isLocal, let session else { return }
        guard pollSchedule.canCheck(now: Date()) else { return }
        probing = true
        defer { probing = false }
        var folders = [currentDirId]
        if let domainID = registeredDomainID ?? profile.domainIdentifier {
            let tracked = ChangeTrackingStore(directory: AppIdentifiers.fileProviderChangesDirectory, domain: domainID).load().recent
            folders += tracked.prefix(32)
        }
        let changed: Bool
        do {
            changed = try await remoteProbe.check(session: session, folders: folders)
        } catch {
            pollSchedule.record(.failed, at: Date())
            return
        }
        pollSchedule.record(changed ? .changed : .unchanged, at: Date())
        guard changed else { return }
        await signalFileProviderRefresh()
        if !isBusy { try? await reloadListing() }
    }

    private func signalFileProviderRefresh() async {
        guard registeredDomainID != nil, let domain = fileProviderDomain else { return }
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: .rootContainer)
        try? await manager.signalEnumerator(for: .workingSet)
    }

    // MARK: - Back Up Vault Key (macOS 1.1.0 parity)

    /// Copies `masterkey.cryptomator` and `vault.cryptomator` byte for byte into a new
    /// private temp folder (never decrypted, no password needed) and returns it for the
    /// export picker. Works locked or unlocked. The caller deletes the folder afterwards.
    func backupVaultKey() async -> URL? {
        isBusy = true
        defer { isBusy = false }
        do {
            let store = try makeStore()
            let location = try makeLocation()
            let parent = FileManager.default.temporaryDirectory
                .appendingPathComponent("cryptomako-keybackup-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let folder = try await VaultKeyBackup.write(store: store, location: location, vaultName: profile.name, into: parent)
            statusMessage = "Vault key copied. Choose where to save it."
            lastError = nil
            return folder
        } catch {
            let message = "Back Up Vault Key failed: " + S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket)
            statusMessage = message
            lastError = message
            return nil
        }
    }

    /// Delete the temp copy once the export picker is done (copied or cancelled).
    static func discardKeyBackup(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    /// Forget this vault on this device: lock, remove its Files location and its
    /// Keychain items. Never touches the bucket.
    func forgetLocalState() async {
        await lock()
        CredentialStore.delete(account: profile.secretKeyAccount)
        CredentialStore.delete(account: profile.passwordAccount)
        CredentialStore.delete(account: profile.secretKeyAccount, useAccessGroup: false)
        CredentialStore.delete(account: profile.passwordAccount, useAccessGroup: false)
        secretKey = ""
        password = ""
    }

    // MARK: - Internals

    private func reloadListing() async throws {
        guard let session else { return }
        let listed = try await session.list(dirId: currentDirId)
        nodes = listed.sorted { lhs, rhs in
            if lhs.kind != rhs.kind {
                return lhs.kind == .directory && rhs.kind != .directory
            }
            return lhs.cleartextName.localizedCaseInsensitiveCompare(rhs.cleartextName) == .orderedAscending
        }
    }

    /// Best-effort wipe of host temp cleartext from open/preview.
    private static func scrubOpenTemps() {
        let tmp = FileManager.default.temporaryDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: tmp,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for url in items where url.lastPathComponent.hasPrefix("cryptomako-open-")
            || url.lastPathComponent.hasPrefix("cryptomako-keybackup-")
            || url.lastPathComponent.hasPrefix("cryptomako-enc-")
            || url.lastPathComponent.hasPrefix("cryptomako-") && url.pathExtension == "out"
        {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func makeLocation() throws -> VaultLocation {
        try VaultListModel.location(for: settings)
    }

    private func makeStore() throws -> any ObjectStore {
        try VaultListModel.store(for: settings, secretKey: secretKey)
    }
}

enum UnlockError: Error, LocalizedError {
    case httpsRequired
    case incompleteS3
    case missingLocalPath

    var errorDescription: String? {
        switch self {
        case .httpsRequired:
            return "The endpoint URL must start with https://."
        case .incompleteS3:
            return "Enter the endpoint URL, bucket, access key ID and secret access key."
        case .missingLocalPath:
            return "Enter the path to the local vault folder."
        }
    }
}
