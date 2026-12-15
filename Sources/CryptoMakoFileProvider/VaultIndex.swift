import CryptoMakoS3
import CryptoMakoShared
import CryptoMakoVault
import FileProvider
import Foundation
import OSLog

/// The extension has no console of its own; `log stream --predicate
/// 'subsystem == "net.gschimmel.cryptomako.ios"'` is the only practical way to see
/// why an unlock failed, since every failure has to surface as `notAuthenticated`.
let log = Logger(subsystem: "net.gschimmel.cryptomako.ios", category: "fileprovider")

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

    init(domainIdentifier: String) {
        self.domainIdentifier = domainIdentifier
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
    }


    // MARK: Change tracking (for enumerateChanges)

    /// Identifiers the system last saw per enumerated directory.
    private var snapshots: [String: Set<String>] = [:]
    /// Identifiers retired by renames/moves (encrypted names are part of file ids).
    private var retired: Set<String> = []

    func retire(_ identifier: String) {
        retired.insert(identifier)
    }

    /// Records what a full enumeration returned for dirId.
    func recordSnapshot(dirId: String, identifiers: Set<String>) {
        snapshots[dirId] = identifiers
        retired.subtract(identifiers)
    }

    /// Records a fresh listing and returns identifiers to report as deleted:
    /// whatever disappeared from this directory plus retired ids.
    func takeDeletions(dirId: String, current: Set<String>) -> [String] {
        let previous = snapshots[dirId] ?? []
        snapshots[dirId] = current
        var gone = previous.subtracting(current)
        gone.formUnion(retired.subtracting(current))
        retired.removeAll()
        return Array(gone)
    }

    /// Directories the system has enumerated in this process (re-checked by the working set).
    func trackedDirectories(limit: Int = 64) -> [String] {
        Array(snapshots.keys.prefix(limit))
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
    private func resolveVault() throws -> (settings: VaultSettings, passwordAccount: String, secretKeyAccount: String) {
        switch VaultProfilesStore.resolve(domainIdentifier: domainIdentifier) {
        case .profile(let profile):
            // "Keep in Files after CryptoMako closes" off: only while the app has this
            // vault unlocked (since the device last started).
            if !profile.staysInFilesWhenAppCloses, !AppUnlockMarker.isUnlockedInApp(vaultID: profile.id) {
                log.info("vault requires an unlock in the app first")
                throw NSFileProviderError(.notAuthenticated)
            }
            return (profile.settings, profile.passwordAccount, profile.secretKeyAccount)
        case .legacyUnmigrated:
            guard let settings = VaultSettings.load() else {
                log.error("no settings at \(VaultSettings.cliConfigURL.path, privacy: .public)")
                throw NSFileProviderError(.notAuthenticated)
            }
            return (settings, AppIdentifiers.passwordAccount, AppIdentifiers.secretKeyAccount)
        case .orphan:
            log.error("no vault claims domain \(self.domainIdentifier, privacy: .public)")
            throw NSFileProviderError(.notAuthenticated)
        case .unreadable:
            log.error("vaults.json is unreadable; refusing to guess which vault this is")
            throw NSFileProviderError(.notAuthenticated)
        }
    }

    /// Reads the passphrase from the Keychain access group shared with the host app.
    private func vaultPassword(account: String) throws -> String {
        guard let value = try? CredentialStore.readSharedOrLocal(account: account),
              !value.isEmpty
        else {
            log.error("no vault password available")
            throw NSFileProviderError(.notAuthenticated)
        }
        return value
    }

    private func unlock() async throws -> VaultSession {
        let vault = try resolveVault()
        let settings = vault.settings
        let password = try vaultPassword(account: vault.passwordAccount)

        // Product File Provider is remote-only. Local mode is for CLI/tests — mounting
        // a local vault would encourage CloudStorage materialization as if it were the vault.
        if settings.isLocal {
            log.error("File Provider refuses Local storage mode (remote-only product)")
            throw NSFileProviderError(.notAuthenticated)
        }

        guard settings.isComplete, let endpoint = URL(string: settings.endpoint) else {
            log.error("settings incomplete for S3")
            throw NSFileProviderError(.notAuthenticated)
        }
        let secretKey: String
        do {
            secretKey = try CredentialStore.readSharedOrLocal(account: vault.secretKeyAccount)
        } catch {
            log.error("no S3 secret key available")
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
            log.error("S3 unlock failed: \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
            throw NSFileProviderError(.notAuthenticated)
        }
    }
}
