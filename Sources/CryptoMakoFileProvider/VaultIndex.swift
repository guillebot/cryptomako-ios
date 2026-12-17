import CryptoMakoS3
import CryptoMakoShared
import CryptoMakoVault
import FileProvider
import Foundation
import OSLog

/// The extension has no console of its own; `log stream --predicate
/// 'subsystem == "net.gschimmel.cryptomako.ios"'` is the only practical way to see
/// why an unlock failed, since every failure has to surface as `notAuthenticated`.
let log = CMLog(category: "fileprovider")

/// Opaque error code for `.public` log fields. Error *descriptions* may embed
/// cleartext vault names/paths (e.g. `VaultError.alreadyExists`), so those are
/// always logged `.private`; this domain/code pair is safe to keep public.
func logErrorCode(_ error: Error) -> String {
    let ns = error as NSError
    return "[\(ns.domain)#\(ns.code)]"
}

/// Owns the unlocked `VaultSession` and a `DirectoryIndex`.
actor VaultIndex {
    /// The File Provider domain this extension instance serves. One domain per vault.
    private let domainIdentifier: String
    private var cachedSession: VaultSession?
    private var index: DirectoryIndex?

    /// Tests: replaces Keychain + S3 unlock with an injected session (and its vault id).
    typealias Unlocker = @Sendable () async throws -> (session: VaultSession, vaultID: String)
    private let unlocker: Unlocker?
    private let profilesURL: URL?
    /// App-group defaults for AppUnlockMarker (nil = the real App Group suite).
    private let markerDefaults: UserDefaults?
    private let now: @Sendable () -> Date

    init(domainIdentifier: String) {
        self.init(domainIdentifier: domainIdentifier, changesDirectory: AppIdentifiers.fileProviderChangesDirectory)
    }

    init(
        domainIdentifier: String,
        changesDirectory: URL?,
        profilesURL: URL? = VaultProfilesStore.defaultURL,
        markerDefaults: UserDefaults? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        unlocker: Unlocker? = nil
    ) {
        self.domainIdentifier = domainIdentifier
        self.profilesURL = profilesURL
        self.markerDefaults = markerDefaults
        self.now = now
        self.unlocker = unlocker
        changes = ChangeEngine(store: ChangeTrackingStore(
            directory: changesDirectory,
            domain: domainIdentifier
        ))
    }

    func session() async throws -> VaultSession {
        if let cachedSession {
            return cachedSession
        }
        let unlocked = try await unlock()
        cachedSession = unlocked
        index = DirectoryIndex(session: unlocked)
        return unlocked
    }

    /// Drop listing cache only. Keep the unlocked session so we do not re-hit
    /// Keychain / S3 unlock after every create/modify/delete.
    func invalidateListing() {
        index = nil
    }

    /// Full teardown (domain tear-down / lock). Clears session and listings.
    func invalidate() {
        cachedSession = nil
        index = nil
        identity = nil
    }


    // MARK: Change tracking (for enumerateChanges)

    /// Persisted per-domain snapshots + anchor state (survives extension relaunches).
    nonisolated let changes: ChangeEngine
    /// Identifiers retired by renames/moves done here (encrypted names are part of file ids).
    private var retired: Set<String> = []
    private var vaultID: String?
    private var identity: (value: String, at: Date)?

    func retire(_ identifier: String) {
        retired.insert(identifier)
    }

    func takeRetired() -> Set<String> {
        defer { retired.removeAll() }
        return retired
    }

    /// Session plus what the sync anchor is made of: the vault identity (re-read from
    /// S3 at most every 15 s, always when fresh is true) and the app's unlock epoch.
    /// A replaced vault drops the cached session (its masterkey is gone).
    func tracking(fresh: Bool) async throws -> (session: VaultSession, identity: String, epoch: Int) {
        var unlocked = try await session()
        if fresh || identity == nil || now().timeIntervalSince(identity!.at) > 15 {
            let current = try await unlocked.identityFingerprint()
            if let previous = identity?.value, previous != current {
                log.info?.info("vault at this location was replaced; dropping session")
                invalidate()
                unlocked = try await session()
            }
            identity = (current, now())
        }
        let epoch = vaultID.map { AppUnlockMarker.epoch(vaultID: $0, store: markerDefaults) } ?? 0
        return (unlocked, identity!.value, epoch)
    }

    /// For currentSyncAnchor: no network, nil before the first enumeration.
    func cachedAnchor() -> SyncAnchorToken? {
        guard let identity else { return nil }
        let epoch = vaultID.map { AppUnlockMarker.epoch(vaultID: $0, store: markerDefaults) } ?? 0
        return changes.currentAnchor(identity: identity.value, epoch: epoch)
    }

    func children(of dirId: String) async throws -> [VaultNode] {
        try await directoryIndex().children(of: dirId)
    }

    func directoryInfo(dirId: String, hintParent: String? = nil) async throws -> DirectoryIndex.DirInfo? {
        try await directoryIndex().directoryInfo(dirId: dirId, hintParent: hintParent)
    }

    func file(parentDirId: String, cipherName: String) async throws -> VaultNode? {
        try await directoryIndex().file(parentDirId: parentDirId, cipherName: cipherName)
    }

    private func directoryIndex() async throws -> DirectoryIndex {
        let unlocked = try await session()
        if let index {
            return index
        }
        let rebuilt = DirectoryIndex(session: unlocked)
        index = rebuilt
        return rebuilt
    }

    /// Which vault (settings + Keychain accounts) this domain serves. Fails closed when
    /// `vaults.json` exists but no vault claims the domain, so a stale domain can
    /// never open another vault with the wrong credentials.
    private func resolveVault() throws -> (id: String, settings: VaultSettings, passwordAccount: String, secretKeyAccount: String) {
        switch VaultProfilesStore.resolve(domainIdentifier: domainIdentifier, storeURL: profilesURL) {
        case .profile(let profile):
            // "Keep in Files after CryptoMako closes" off: only while the app has this
            // vault unlocked (since the device last started).
            if !profile.staysInFilesWhenAppCloses, !AppUnlockMarker.isUnlockedInApp(vaultID: profile.id, store: markerDefaults) {
                log.info?.info("vault requires an unlock in the app first")
                throw NSFileProviderError(.notAuthenticated)
            }
            return (profile.id, profile.settings, profile.passwordAccount, profile.secretKeyAccount)
        case .legacyUnmigrated:
            guard let settings = VaultSettings.load() else {
                log.error?.error("no settings at \(VaultSettings.cliConfigURL.path, privacy: .private)")
                throw NSFileProviderError(.notAuthenticated)
            }
            return ("legacy", settings, AppIdentifiers.passwordAccount, AppIdentifiers.secretKeyAccount)
        case .orphan:
            log.error?.error("no vault claims domain \(self.domainIdentifier, privacy: .public)")
            throw NSFileProviderError(.notAuthenticated)
        case .unreadable:
            log.error?.error("vaults.json is unreadable; refusing to guess which vault this is")
            throw NSFileProviderError(.notAuthenticated)
        }
    }

    /// Reads the passphrase from the Keychain access group shared with the host app.
    private func vaultPassword(account: String) throws -> String {
        guard let value = try? CredentialStore.readSharedOrLocal(account: account),
              !value.isEmpty
        else {
            log.error?.error("no vault password available")
            throw NSFileProviderError(.notAuthenticated)
        }
        return value
    }

    private func unlock() async throws -> VaultSession {
        if let unlocker {
            let injected = try await unlocker()
            vaultID = injected.vaultID
            return injected.session
        }
        let vault = try resolveVault()
        vaultID = vault.id
        let settings = vault.settings
        let password = try vaultPassword(account: vault.passwordAccount)

        // Product File Provider is remote-only. Local mode is for CLI/tests — mounting
        // a local vault would encourage CloudStorage materialization as if it were the vault.
        if settings.isLocal {
            log.error?.error("File Provider refuses Local storage mode (remote-only product)")
            throw NSFileProviderError(.notAuthenticated)
        }

        guard settings.isComplete, let endpoint = URL(string: settings.endpoint) else {
            log.error?.error("settings incomplete for S3")
            throw NSFileProviderError(.notAuthenticated)
        }
        let secretKey: String
        do {
            secretKey = try CredentialStore.readSharedOrLocal(account: vault.secretKeyAccount)
        } catch {
            log.error?.error("no S3 secret key available")
            throw NSFileProviderError(.notAuthenticated)
        }
        let netPrefs = AppPreferences.load()
        let proxyPassword = try? CredentialStore.readSharedOrLocal(
            account: AppIdentifiers.proxyPasswordAccount
        )
        let store = S3ObjectStore(
            settings: S3Settings(
                endpoint: endpoint,
                region: settings.region,
                bucket: settings.bucket,
                accessKey: settings.accessKey,
                secretKey: secretKey,
                pathStyle: true
            ),
            configureSession: { netPrefs.applyProxy(to: $0, password: proxyPassword) }
        )
        let location = VaultLocation(
            endpoint: endpoint,
            region: settings.region,
            bucket: settings.bucket,
            prefix: settings.normalizedPrefix,
            accessKey: settings.accessKey
        )
        do {
            return try await VaultSession.unlock(location: location, passphrase: password, store: store)
        } catch {
            log.error?.error("S3 unlock failed: \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
            throw NSFileProviderError(.notAuthenticated)
        }
    }
}
