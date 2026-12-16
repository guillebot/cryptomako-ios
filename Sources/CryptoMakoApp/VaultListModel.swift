import Foundation
import SwiftUI
import FileProvider
import CryptoMakoS3
import CryptoMakoShared
import CryptoMakoVault

enum VaultListError: Error, LocalizedError, Equatable {
    case duplicate(String)
    case existingVaultHere
    case noVaultHere
    case partialVault([String])
    case badName(String)
    case storeUnreadable

    var errorDescription: String? {
        switch self {
        case .duplicate(let name):
            return "This vault is already added as “\(name)”."
        case .existingVaultHere:
            return "There's already a vault at this bucket and prefix. Choose Open Existing Vault instead. Nothing was changed."
        case .noVaultHere:
            return "No vault was found at this bucket and prefix (vault.cryptomator is missing). Check the prefix, or choose Create New Vault."
        case .partialVault(let keys):
            return "Some vault files exist here but not a complete vault (\(keys.joined(separator: ", "))). CryptoMako won't create or open a vault here. Nothing was changed."
        case .badName(let why):
            return why
        case .storeUnreadable:
            return "The vault list can't be read, so CryptoMako won't change it. Use Start Over or restore the file first."
        }
    }
}

/// Owns the vault list (vaults.json), one \`VaultAppModel\` per vault, and the
/// Backup sources. Migrates a single-vault install to vault #1 on first launch
/// without moving or deleting anything (macOS 1.2.x parity).
@MainActor
final class VaultListModel: ObservableObject {
    @Published private(set) var store: VaultProfilesStore
    @Published private(set) var vaults: [VaultAppModel] = []
    /// Sources whose destination vault was removed (never run; shown as a warning).
    @Published private(set) var orphanedSources: [BackupSource] = []
    @Published var startupError: String?
    /// vaults.json exists but can't be read: show recovery, block every write.
    @Published private(set) var unreadableStore: VaultProfilesStore.UnreadableStoreError?
    /// Vault the Share inbox imports into (the one unlocked or opened last).
    @Published private(set) var activeVaultID: String?

    private let storeURL: URL?
    /// File Provider domains used by "Leave no traces when locked".
    let traceDomains: any FileProviderDomainManaging
    /// Shown after an automatic lock had to postpone clearing a vault's local copies.
    @Published var deferredClearNotice: String?

    init(storeURL: URL? = VaultProfilesStore.defaultURL, traceDomains: any FileProviderDomainManaging = SystemFileProviderDomains()) {
        self.storeURL = storeURL
        self.traceDomains = traceDomains
        var loaded = VaultProfilesStore()
        var problem: String?
        var unreadable: VaultProfilesStore.UnreadableStoreError?
        do {
            let result = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL)
            loaded = result.store
        } catch let error as VaultProfilesStore.UnreadableStoreError {
            unreadable = error
        } catch {
            problem = "Couldn't open the vault list: \(error.localizedDescription)"
        }
        store = loaded
        startupError = problem
        unreadableStore = unreadable
        // Sources saved by single-vault builds go to vault #1, as before; make that explicit.
        if let first = (loaded.legacyProfile ?? loaded.profiles.first)?.id {
            var sources = BackupSourcesStore.load()
            if sources.assignMissingDestinations(to: first) {
                try? sources.save()
            }
        }
        vaults = loaded.profiles.map { VaultAppModel(profile: $0, list: self) }
        reloadBackupSources()
        _ = ShareInbox.purgeStale()
        guard unreadable == nil else { return }
        Task {
            await self.adoptLegacyDomainIfNeeded()
            await self.renameFilesDomainsIfNeeded()
            // "Leave no traces when locked": a fresh launch starts locked, so clear every
            // such vault now (covers a crash or kill that skipped the lock). Before auto-unlock.
            await self.launchTraceSweep()
            await self.unlockOnLaunch()
        }
    }

    /// The user chose Start Over after an unreadable vault list: the file stays backed up,
    /// a new list is created (migrating single-vault settings if there are any).
    func startOverAfterUnreadableStore() {
        do {
            let result = try VaultProfilesStore.startOver(storeURL: storeURL)
            store = result.store
            unreadableStore = nil
            startupError = nil
            vaults = result.store.profiles.map { VaultAppModel(profile: $0, list: self) }
            reloadBackupSources()
            Task { await self.adoptLegacyDomainIfNeeded() }
        } catch {
            startupError = "Couldn't start over: \(error.localizedDescription)"
        }
    }

    /// Try reading the vault list again (e.g. after restoring the file).
    func retryUnreadableStore() {
        do {
            let result = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL)
            store = result.store
            unreadableStore = nil
            vaults = result.store.profiles.map { VaultAppModel(profile: $0, list: self) }
            reloadBackupSources()
            Task {
                await self.launchTraceSweep()
                await self.unlockOnLaunch()
            }
        } catch let error as VaultProfilesStore.UnreadableStoreError {
            unreadableStore = error
        } catch {
            startupError = "Couldn't open the vault list: \(error.localizedDescription)"
        }
    }

    func vault(id: String?) -> VaultAppModel? {
        guard let id else { return nil }
        return vaults.first { $0.id == id }
    }

    var activeVault: VaultAppModel? {
        vault(id: activeVaultID) ?? vaults.first(where: \.isUnlocked)
    }

    func noteActive(_ id: String) {
        activeVaultID = id
    }

    func names(except id: String?) -> [String] {
        store.profiles.filter { $0.id != id }.map(\.name)
    }

    /// Files location names of every other vault (they must be unique in Files).
    func filesNames(except id: String?) -> [String] {
        store.profiles.filter { $0.id != id }.map(\.filesName)
    }

    // MARK: Persistence

    /// Save one profile into vaults.json. The migrated vault also mirrors its settings
    /// into the legacy settings.json, so an older build (or the extension before the
    /// app relaunches) still finds it.
    func persist(_ profile: VaultProfile) throws {
        guard unreadableStore == nil else { throw VaultListError.storeUnreadable }
        var next = store
        next.upsert(profile)
        try next.save(to: storeURL)
        store = next
        if profile.usesLegacyStorage, storeURL == VaultProfilesStore.defaultURL {
            try? profile.settings.save()
        }
        vault(id: profile.id)?.refreshProfile(profile)
    }

    func reloadBackupSources() {
        let all = BackupSourcesStore.load().sources
        for vault in vaults {
            vault.backupSources = BackupDestinations.sources(for: vault.id, in: all, store: store)
        }
        orphanedSources = BackupDestinations.missingDestination(all, store: store)
    }

    func removeOrphanedSource(id: String) {
        var sources = BackupSourcesStore.load()
        sources.removeSource(id: id)
        try? sources.save()
        reloadBackupSources()
    }

    // MARK: Add / create / remove

    /// Validates the name and connection, then either opens the existing vault there
    /// (\`create == false\`) or creates a new one after the write check (\`create == true\`).
    /// Nothing is saved unless the vault unlocks.
    func addVault(
        name rawName: String,
        settings rawSettings: VaultSettings,
        secretKey: String,
        password: String,
        create: Bool
    ) async throws -> VaultAppModel {
        guard unreadableStore == nil else { throw VaultListError.storeUnreadable }
        var settings = rawSettings
        settings.normalizeForSave()
        let name = VaultDisplayName.normalize(rawName)
        if let problem = VaultDisplayName.problem(name, others: names(except: nil)) {
            throw VaultListError.badName(problem.description)
        }
        let objectStore = try Self.store(for: settings, secretKey: secretKey)
        let location = try Self.location(for: settings)
        let session: VaultSession
        do {
            let probe = try await VaultCreator.probe(store: objectStore, location: location)
            switch (probe, create) {
            case (.existingVault, true): throw VaultListError.existingVaultHere
            case (.empty, false): throw VaultListError.noVaultHere
            case (.partialVault(let keys), _): throw VaultListError.partialVault(keys)
            default: break
            }
            if create {
                session = try await VaultCreator.create(store: objectStore, location: location, passphrase: password)
            } else {
                session = try await VaultSession.unlock(location: location, passphrase: password, store: objectStore)
            }
        } catch let error as VaultListError {
            throw error
        } catch let error as VaultCreator.CreateError {
            throw error
        } catch {
            throw ExplainedError(S3ErrorExplainer.humanReadable(error, bucket: settings.isLocal ? nil : settings.bucket))
        }

        // Already on this device (locked or not): refuse before saving credentials or
        // touching any Files location.
        let domainID = VaultProfilesStore.filesDomainIdentifier(jti: session.config.jti, isLocal: settings.isLocal)
        if let other = store.existingVault(domainIdentifier: domainID, settings: settings) {
            throw VaultListError.duplicate(other.name)
        }
        let profile = VaultProfile(name: name, settings: settings, domainIdentifier: domainID)
        try CredentialStore.saveSharedOrLocal(secretKey, account: profile.secretKeyAccount)
        try CredentialStore.saveSharedOrLocal(password, account: profile.passwordAccount)
        do {
            try persist(profile)
        } catch {
            CredentialStore.delete(account: profile.secretKeyAccount)
            CredentialStore.delete(account: profile.passwordAccount)
            throw error
        }
        let controller = VaultAppModel(profile: profile, list: self)
        vaults.append(controller)
        reloadBackupSources()
        activeVaultID = profile.id
        await controller.adopt(session: session)
        return controller
    }

    /// Remove a vault from this device: lock it, remove its Files location and Keychain
    /// items, drop it from vaults.json. Never deletes anything in the bucket. Its Backup
    /// sources stay listed with a warning until removed or re-pointed.
    func removeVault(id: String) async throws {
        guard unreadableStore == nil else { throw VaultListError.storeUnreadable }
        guard let controller = vault(id: id) else { return }
        await controller.forgetLocalState()
        var next = store
        next.remove(id: id)
        try next.save(to: storeURL)
        store = next
        vaults.removeAll { $0.id == id }
        if activeVaultID == id { activeVaultID = nil }
        reloadBackupSources()
    }

    // MARK: Remote change pickup

    private var pollTask: Task<Void, Never>?

    /// Foreground: signal Files and check every unlocked vault right away, then keep
    /// checking on each vault's RemotePollSchedule (30 s, 60 s while idle, up to 5 min
    /// backoff when offline). Nothing runs in the background.
    func sceneBecameActive() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            guard let self else { return }
            for vault in self.vaults where vault.isUnlocked {
                await vault.refreshFilesFromRemote()
                await vault.pollRemoteChanges()
            }
            while !Task.isCancelled {
                let now = Date()
                let unlocked = self.vaults.filter(\.isUnlocked)
                let delay = unlocked.map { $0.pollSchedule.nextDelay(now: now) }.min() ?? RemotePollSchedule.base
                try? await Task.sleep(for: .seconds(max(1, delay)))
                guard !Task.isCancelled else { return }
                for vault in self.vaults where vault.isUnlocked && vault.pollSchedule.isDue(now: Date()) {
                    await vault.pollRemoteChanges()
                }
            }
        }
    }

    func sceneLeftForeground() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Existing Files locations get the vault's current name ("CryptoMako - <vault
    /// name>" unless the user chose one) in place: same identifier, so downloaded
    /// copies stay. Only domains a vault claims; never removes anything.
    private func renameFilesDomainsIfNeeded() async {
        guard let existing = try? await NSFileProviderManager.domains() else { return }
        let registered = existing.map { FilesDomainNaming.Registered(identifier: $0.identifier.rawValue, displayName: $0.displayName) }
        for (identifier, name) in FilesDomainNaming.renames(registered: registered, profiles: store.profiles) {
            let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(identifier), displayName: name)
            try? await NSFileProviderManager.add(domain)
        }
    }

    // MARK: Leave no traces when locked

    func noteDeferredClear(vaultName: String, reasons: [String]) {
        deferredClearNotice = "“\(vaultName)” is locked, but its local copies stay on this device until its unsynced changes are saved (\(reasons.joined(separator: "; "))). CryptoMako deletes them after that, or at the next launch if they're saved by then."
    }

    /// Launch: clear every vault with the setting on (none is unlocked yet) and any
    /// clear postponed earlier. Vaults with unsynced changes stay postponed.
    func launchTraceSweep() async {
        // Snapshots from builds <= 109 stored cleartext folder names: hash them now.
        ChangeTrackingStore.migrateAllSnapshots(in: AppIdentifiers.fileProviderChangesDirectory)
        BackupExclusion.applyForNoTracesVaults(store: store)
        let pending = PendingTraceClears.load()
        for profile in TraceCleaner.launchSweepCandidates(store: store, pending: pending) {
            guard let vault = vault(id: profile.id), !vault.isUnlocked else { continue }
            if !profile.leavesNoTracesWhenLocked {
                PendingTraceClears.remove(profile.id)
                continue
            }
            await vault.clearTracesIfSafe(launch: true)
        }
        // Pending ids of vaults that no longer exist.
        let known = Set(store.profiles.map(\.id))
        PendingTraceClears.save(PendingTraceClears.load().intersection(known))
    }

    /// The app left the foreground: vaults with the setting on lock and clear (the
    /// pre-setting is the consent). Other vaults are unchanged.
    func lockNoTracesVaultsOnBackground() async {
        for vault in vaults where vault.leavesNoTraces && vault.isUnlocked {
            await vault.lockAutomaticallyForNoTraces()
        }
    }

    /// Back in the foreground, or after transfers: retry postponed clears.
    func retryDeferredClears() async {
        guard !PendingTraceClears.load().isEmpty else { return }
        for vault in vaults {
            await vault.retryDeferredClear()
        }
        if PendingTraceClears.load().isEmpty { deferredClearNotice = nil }
    }

    /// Unlocked vaults with the setting on (Lock All asks once for these).
    var unlockedNoTracesVaults: [VaultAppModel] {
        vaults.filter { $0.leavesNoTraces && $0.isUnlocked }
    }

    /// Lock every vault (each removes only its own Files location).
    func lockAll() async {
        for vault in vaults {
            // Manual lock of a no-traces vault: wait up to 45 s for uploads; if still
            // pending, lock without erasing (changes kept, erase retried later).
            if vault.leavesNoTraces, vault.isUnlocked, !(await vault.waitForUploads()) {
                await vault.lockWithoutErasing()
                continue
            }
            await vault.lock()
        }
    }

    // MARK: Launch

    /// Adopt the Files domain an older build registered for the migrated vault, so it
    /// keeps its identifier (and its downloaded copies).
    private func adoptLegacyDomainIfNeeded() async {
        guard store.legacyProfile?.domainIdentifier == nil, store.legacyProfile != nil else { return }
        let registered = ((try? await NSFileProviderManager.domains()) ?? []).map(\.identifier.rawValue)
        var next = store
        guard next.adoptLegacyDomain(registeredDomainIDs: registered),
              let adopted = next.legacyProfile else { return }
        try? persist(adopted)
    }

    /// Per-vault auto-connect: unlock vaults with "Unlock when the app opens" on.
    private func unlockOnLaunch() async {
        for vault in vaults where vault.settings.autoReconnect && !vault.password.isEmpty && vault.settings.isComplete {
            await vault.unlock()
        }
        // "Keep in Files after CryptoMako closes" off: a fresh launch means locked, so the
        // Files location goes too (the extension also refuses without an unlock here).
        for vault in vaults where !vault.profile.staysInFilesWhenAppCloses && !vault.isUnlocked {
            AppUnlockMarker.clear(vaultID: vault.id)
            await vault.removeFileProviderDomains()
        }
    }

    /// Shared files: each vault imports what was shared to it; files from older builds
    /// (no vault chosen) go to the vault opened last.
    func importSharedFiles() async {
        for vault in vaults where vault.isUnlocked {
            await vault.importShareInbox(includeUnassigned: vault.id == activeVault?.id)
        }
    }

    // MARK: Store / location builders

    static func location(for settings: VaultSettings) throws -> VaultLocation {
        if settings.isLocal {
            return .local(prefix: "")
        }
        guard let endpoint = URL(string: settings.endpoint),
              endpoint.scheme?.lowercased() == "https"
        else {
            throw UnlockError.httpsRequired
        }
        return VaultLocation(
            endpoint: endpoint,
            region: settings.region.isEmpty ? "us-east-1" : settings.region,
            bucket: settings.bucket,
            prefix: settings.normalizedPrefix,
            accessKey: settings.accessKey
        )
    }

    static func store(for settings: VaultSettings, secretKey: String) throws -> any ObjectStore {
        if settings.isLocal {
            let path = settings.localVaultPath
            guard !path.isEmpty else { throw UnlockError.missingLocalPath }
            return DirectoryObjectStore(root: URL(fileURLWithPath: path))
        }
        guard let endpoint = URL(string: settings.endpoint),
              endpoint.scheme?.lowercased() == "https"
        else {
            throw UnlockError.httpsRequired
        }
        guard !settings.bucket.isEmpty, !settings.accessKey.isEmpty, !secretKey.isEmpty else {
            throw UnlockError.incompleteS3
        }
        let prefs = AppPreferences.load()
        let proxyPassword = try? CredentialStore.readSharedOrLocal(account: AppIdentifiers.proxyPasswordAccount)
        return S3ObjectStore(
            settings: S3Settings(
                endpoint: endpoint,
                region: settings.region.isEmpty ? "us-east-1" : settings.region,
                bucket: settings.bucket,
                accessKey: settings.accessKey,
                secretKey: secretKey,
                pathStyle: true
            ),
            configureSession: { prefs.applyProxy(to: $0, password: proxyPassword) }
        )
    }
}

/// An error whose text was already made plain-language.
struct ExplainedError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

