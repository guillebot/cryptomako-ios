import CryptoKit
import CryptoMakoS3
import CryptoMakoShared
import Foundation

// File Provider change tracking without an S3 change feed.
//
// S3 can't say "what changed since X", so every enumerateChanges re-lists the folder
// and diffs it against the snapshot of what the system was last told (persisted, so a
// relaunched extension still knows what to delete). When that's impossible, the anchor
// is reported as expired and the system re-enumerates from scratch instead of being
// told "no changes": a different vault at the same location (identity), a new unlock
// (epoch), an unknown anchor format, or no snapshot for the folder.

/// Fingerprint of the vault at a location: vault.cryptomator + masterkey.cryptomator
/// bytes and the root dirid.c9r version. Changes when the vault is wiped and recreated.
public enum VaultIdentity {
    public static func fingerprint(store: any ObjectStore, location: VaultLocation, rootCipherPrefix: String) async throws -> String {
        var hasher = SHA256()
        hasher.update(data: try await store.getObject(key: location.key("vault.cryptomator")))
        hasher.update(data: Data([0]))
        hasher.update(data: try await store.getObject(key: location.key("masterkey.cryptomator")))
        hasher.update(data: Data([0]))
        if let root = try? await store.headObject(key: rootCipherPrefix + "dirid.c9r") {
            hasher.update(data: Data("\(root.size)|\(root.eTag ?? "")".utf8))
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

extension VaultSession {
    public func identityFingerprint() async throws -> String {
        try await VaultIdentity.fingerprint(store: store, location: location, rootCipherPrefix: rootCipherPrefix)
    }

    /// Cheap remote fingerprint of one folder: a single LIST of its ciphertext prefix
    /// (keys, sizes, ETags), nothing decrypted. Equal fingerprints = nothing changed.
    public func listingFingerprint(dirId: String) async throws -> String {
        let prefix = try withCryptor {
            try DirLayout.ciphertextDirectoryPrefix(prefix: location.prefix, cryptor: cryptor, dirId: dirId)
        }
        let listing = try await store.listImmediate(prefix: prefix)
        var lines = listing.objects.map { "\($0.key)|\($0.size)|\($0.eTag ?? "")" }
        lines += listing.commonPrefixes.map { "p|\($0)" }
        lines.sort()
        var hasher = SHA256()
        for line in lines { hasher.update(data: Data((line + "\n").utf8)) }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// What enumerateChanges/currentSyncAnchor hand to the system.
public struct SyncAnchorToken: Codable, Equatable, Sendable {
    public static let formatVersion = 2
    public var version: Int
    public var identity: String
    public var epoch: Int
    public var generation: Int

    public init(identity: String, epoch: Int, generation: Int) {
        self.version = Self.formatVersion
        self.identity = identity
        self.epoch = epoch
        self.generation = generation
    }

    public var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// nil for anything that isn't a current-format token (e.g. the old timestamp anchors).
    public init?(data: Data) {
        guard let token = try? JSONDecoder().decode(SyncAnchorToken.self, from: data),
              token.version == Self.formatVersion else { return nil }
        self = token
    }
}

/// Item identifier -> version string, as last reported to the system for one folder.
public struct ListingSnapshot: Codable, Equatable, Sendable {
    public var entries: [String: String]

    public init(entries: [String: String] = [:]) { self.entries = entries }

    public init(nodes: [VaultNode]) {
        var entries: [String: String] = [:]
        for node in nodes where node.kind != .symlink {
            entries[ItemIdentifier.of(node).rawValue] = Self.version(of: node)
        }
        self.entries = entries
    }

    /// Stored key + ETag + size for files; stored key + hashed name for folders.
    /// Folder names are stored as "h1:" + SHA-256 (hex), never cleartext (build 110, like
    /// Mac 1.2.10). A rename still changes the version. Snapshots written by older builds
    /// hold cleartext folder names; they are migrated on load (see ChangeTrackingStore).
    public static func version(of node: VaultNode) -> String {
        switch node.kind {
        case .directory: return "\(node.ciphertextKey)|\(hashedName(node.cleartextName))"
        default: return "\(node.ciphertextKey)|\(node.eTag ?? "")|\(node.size ?? -1)"
        }
    }

    public static let hashPrefix = "h1:"

    public static func hashedName(_ name: String) -> String {
        hashPrefix + SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Directory item identifiers are "d:<parent>/<dirId>"; file ones carry the cipher name.
    static func isDirectoryIdentifier(_ id: String) -> Bool { id.hasPrefix("d:") }

    /// Replace cleartext folder names in an older snapshot with their hashes.
    /// Returns true when something changed.
    static func migrateCleartextNames(_ snapshot: inout ListingSnapshot) -> Bool {
        var changed = false
        for (id, version) in snapshot.entries where isDirectoryIdentifier(id) {
            guard let bar = version.firstIndex(of: "|") else { continue }
            let name = String(version[version.index(after: bar)...])
            if name.hasPrefix(hashPrefix) { continue }
            snapshot.entries[id] = String(version[..<bar]) + "|" + hashedName(name)
            changed = true
        }
        return changed
    }

    /// Identifiers that are new or changed in next, and identifiers gone from it.
    public func diff(to next: ListingSnapshot) -> (updated: Set<String>, deleted: Set<String>) {
        var updated = Set<String>()
        for (id, version) in next.entries where entries[id] != version { updated.insert(id) }
        let deleted = Set(entries.keys).subtracting(next.entries.keys)
        return (updated, deleted)
    }
}

public extension ChangeTrackingStore {
    /// Launch: rewrite every snapshot file an older build left with cleartext folder
    /// names (for every vault), without waiting for Files to open the vault.
    @discardableResult
    static func migrateAllSnapshots(in directory: URL?) -> Int {
        guard let directory,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return 0 }
        var migrated = 0
        for file in files where file.lastPathComponent.hasPrefix("changes-") && file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  var state = try? JSONDecoder().decode(ChangeTrackingState.self, from: data) else { continue }
            var changed = false
            for (dirId, var snapshot) in state.folders where ListingSnapshot.migrateCleartextNames(&snapshot) {
                state.folders[dirId] = snapshot
                changed = true
            }
            guard changed, let out = try? JSONEncoder().encode(state) else { continue }
            try? out.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            migrated += 1
        }
        return migrated
    }
}

/// Persisted per-domain state (one JSON file per File Provider domain).
public struct ChangeTrackingState: Codable, Equatable, Sendable {
    public var identity: String?
    public var epoch: Int?
    public var generation: Int = 0
    public var folders: [String: ListingSnapshot] = [:]
    /// Most recently listed folders first (bounded).
    public var recent: [String] = []
}

public final class ChangeTrackingStore: @unchecked Sendable {
    public static let maxFolders = 200
    private let fileURL: URL?
    private let domain: String
    private let lock = NSLock()
    private var cached: ChangeTrackingState?

    /// directory nil = memory only.
    public init(directory: URL?, domain: String) {
        let safe = domain.replacingOccurrences(of: "/", with: "_")
        fileURL = directory?.appendingPathComponent("changes-\(safe).json")
        self.domain = domain
    }

    public func load() -> ChangeTrackingState {
        lock.withLock {
            if let cached { return cached }
            var state = ChangeTrackingState()
            if let fileURL, let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(ChangeTrackingState.self, from: data) {
                state = decoded
            }
            cached = state
            migrateIfNeeded()
            return cached ?? state
        }
    }

    private func loadLocked() -> ChangeTrackingState {
        var state = ChangeTrackingState()
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(ChangeTrackingState.self, from: data) {
            state = decoded
        }
        cached = state
        migrateIfNeeded()
        return cached ?? state
    }

    /// Older builds stored cleartext folder names. Hash them in memory and rewrite the
    /// file right away, so the cleartext is gone even if nothing else changes.
    private func migrateIfNeeded() {
        guard var state = cached else { return }
        var changed = false
        for (dirId, var snapshot) in state.folders where ListingSnapshot.migrateCleartextNames(&snapshot) {
            state.folders[dirId] = snapshot
            changed = true
        }
        guard changed else { return }
        cached = state
        write(state)
    }

    private func write(_ state: ChangeTrackingState) {
        guard let fileURL else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            excludeFromBackupIfNoTraces(fileURL)
        }
    }

    public func update(_ body: (inout ChangeTrackingState) -> Void) {
        lock.withLock {
            if cached == nil { _ = loadLocked() }
            var state = cached ?? ChangeTrackingState()
            body(&state)
            if state.recent.count > Self.maxFolders {
                for dropped in state.recent[Self.maxFolders...] { state.folders[dropped] = nil }
                state.recent = Array(state.recent.prefix(Self.maxFolders))
            }
            cached = state
            write(state)
        }
    }

    /// "Leave no traces when locked": this vault's snapshots (cleartext folder names,
    /// ciphertext keys, ETags) stay out of device and iCloud backups. An atomic write
    /// replaces the file, so the flag is re-applied after every write.
    private func excludeFromBackupIfNoTraces(_ fileURL: URL) {
        guard case .profile(let profile) = VaultProfilesStore.resolve(domainIdentifier: domain), profile.leavesNoTracesWhenLocked else { return }
        BackupExclusion.exclude(fileURL)
        BackupExclusion.exclude(fileURL.deletingLastPathComponent())
    }
}

/// enumerateItems / enumerateChanges / currentSyncAnchor logic, independent of the
/// FileProvider framework so it can run against FakeS3 and MinIO in tests.
public struct ChangeEngine: Sendable {
    /// Lists one folder (VaultSession.list, or the extension's DirectoryIndex).
    public typealias Lister = (String) async throws -> [VaultNode]

    public enum Changes: Equatable {
        /// Tell the system NSFileProviderError(.syncAnchorExpired): it re-enumerates.
        case expired(reason: String)
        case changes(updated: [VaultNode], deleted: [String], anchor: SyncAnchorToken)

        public static func == (lhs: Changes, rhs: Changes) -> Bool {
            switch (lhs, rhs) {
            case (.expired(let a), .expired(let b)): return a == b
            case (.changes(let u1, let d1, let a1), .changes(let u2, let d2, let a2)):
                return u1.map { ItemIdentifier.of($0).rawValue } == u2.map { ItemIdentifier.of($0).rawValue } && d1 == d2 && a1 == a2
            default: return false
            }
        }
    }

    public let store: ChangeTrackingStore

    public init(store: ChangeTrackingStore) { self.store = store }

    /// Called with the vault identity and unlock epoch seen right now. A different
    /// vault forgets every snapshot (returns true); a new unlock keeps the folder
    /// snapshots but moves to a new anchor, so old anchors expire.
    @discardableResult
    public func begin(identity: String, epoch: Int) -> Bool {
        var replaced = false
        store.update { state in
            if state.identity != identity {
                replaced = state.identity != nil
                state = ChangeTrackingState(identity: identity, epoch: epoch, generation: state.generation + 1)
            } else if state.epoch != epoch {
                state.epoch = epoch
                state.generation += 1
            }
        }
        return replaced
    }

    public func currentAnchor(identity: String, epoch: Int) -> SyncAnchorToken {
        SyncAnchorToken(identity: identity, epoch: epoch, generation: store.load().generation)
    }

    /// Full enumeration of dirId: list, remember what the system now has.
    public func enumerateItems(dirId: String, identity: String, epoch: Int, lister: Lister) async throws -> [VaultNode] {
        begin(identity: identity, epoch: epoch)
        let nodes = try await lister(dirId)
        record(dirId: dirId, snapshot: ListingSnapshot(nodes: nodes))
        return nodes
    }

    /// Changes in dirId since the anchor, or .expired when they can't be computed.
    public func enumerateChanges(dirId: String, from anchorData: Data, identity: String, epoch: Int, lister: Lister) async throws -> Changes {
        guard let anchor = SyncAnchorToken(data: anchorData) else {
            begin(identity: identity, epoch: epoch)
            return .expired(reason: "unknown anchor format")
        }
        if begin(identity: identity, epoch: epoch) || anchor.identity != identity {
            return .expired(reason: "vault replaced")
        }
        if anchor.epoch != epoch { return .expired(reason: "vault unlocked again") }
        guard let previous = store.load().folders[dirId] else { return .expired(reason: "no snapshot for folder") }
        let nodes = try await lister(dirId)
        let next = ListingSnapshot(nodes: nodes)
        let (updatedIds, deletedIds) = previous.diff(to: next)
        record(dirId: dirId, snapshot: next, changed: !updatedIds.isEmpty || !deletedIds.isEmpty)
        let updated = nodes.filter { updatedIds.contains(ItemIdentifier.of($0).rawValue) }
        return .changes(updated: updated, deleted: deletedIds.sorted(), anchor: currentAnchor(identity: identity, epoch: epoch))
    }

    /// Working set: every folder the system has listed (persisted), diffed the same way.
    /// Folders that no longer exist are reported as deleted too (their contents with them).
    public func enumerateWorkingSet(from anchorData: Data, identity: String, epoch: Int, lister: Lister) async throws -> Changes {
        guard let anchor = SyncAnchorToken(data: anchorData) else {
            begin(identity: identity, epoch: epoch)
            return .expired(reason: "unknown anchor format")
        }
        if begin(identity: identity, epoch: epoch) || anchor.identity != identity {
            return .expired(reason: "vault replaced")
        }
        if anchor.epoch != epoch { return .expired(reason: "vault unlocked again") }
        var updated: [VaultNode] = []
        var deleted = Set<String>()
        let state = store.load()
        for dirId in state.recent {
            guard let previous = state.folders[dirId] else { continue }
            let nodes: [VaultNode]
            do {
                nodes = try await lister(dirId)
            } catch ObjectStoreError.notFound {
                nodes = []
            }
            let next = ListingSnapshot(nodes: nodes)
            let (updatedIds, deletedIds) = previous.diff(to: next)
            if updatedIds.isEmpty && deletedIds.isEmpty { continue }
            record(dirId: dirId, snapshot: next, changed: true)
            updated += nodes.filter { updatedIds.contains(ItemIdentifier.of($0).rawValue) }
            deleted.formUnion(deletedIds)
        }
        deleted.subtract(updated.map { ItemIdentifier.of($0).rawValue })
        return .changes(updated: updated, deleted: deleted.sorted(), anchor: currentAnchor(identity: identity, epoch: epoch))
    }

    /// Full enumeration of the working set (after an expired anchor): every tracked
    /// folder plus the root, re-listed and re-recorded.
    public func enumerateWorkingSetItems(identity: String, epoch: Int, lister: Lister) async throws -> [VaultNode] {
        begin(identity: identity, epoch: epoch)
        var folders = store.load().recent
        if !folders.contains("") { folders.append("") }
        var all: [VaultNode] = []
        for dirId in folders {
            let nodes: [VaultNode]
            do {
                nodes = try await lister(dirId)
            } catch ObjectStoreError.notFound {
                store.update { state in
                    state.folders[dirId] = nil
                    state.recent.removeAll { $0 == dirId }
                }
                continue
            }
            record(dirId: dirId, snapshot: ListingSnapshot(nodes: nodes))
            all += nodes
        }
        return all
    }

    /// The folders the working set re-checks (most recent first).
    public var trackedFolders: [String] { store.load().recent }

    private func record(dirId: String, snapshot: ListingSnapshot, changed: Bool = false) {
        store.update { state in
            state.folders[dirId] = snapshot
            state.recent.removeAll { $0 == dirId }
            state.recent.insert(dirId, at: 0)
            if changed { state.generation += 1 }
        }
    }
}

/// Foreground poll in the app: one cheap LIST per tracked folder plus the vault
/// identity; check() returns true only when something differs from the last check.
/// Folders seen for the first time (the first check, or a folder just opened) only
/// set a baseline, so navigating never counts as a remote change.
public final class RemoteChangeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var last: [String: String]?

    public init() {}

    public func check(session: VaultSession, folders: [String]) async throws -> Bool {
        var current: [String: String] = ["#identity": try await session.identityFingerprint()]
        for dirId in Set(folders + [""]) {
            current[dirId] = (try? await session.listingFingerprint(dirId: dirId)) ?? "missing"
        }
        return lock.withLock {
            defer { last = current }
            guard let last else { return false }
            return current.contains { key, value in last[key].map { $0 != value } ?? false }
        }
    }

    public func reset() { lock.withLock { last = nil } }
}
