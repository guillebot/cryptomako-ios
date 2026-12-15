import Foundation

/// Local folders the user wants synced into the vault (backup sources).
///
/// Persisted as app-group JSON (`backup-sources.json`). iOS keeps a security-scoped
/// bookmark so the folder can be re-accessed later; `displayName` is the cleartext
/// folder name under `Backups/` (Android `displayName` / desktop `vaultFolderName`).
public struct BackupSource: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var path: String
    /// Cleartext folder name under `Backups/` in the vault.
    public var vaultFolderName: String
    public var addedAt: Date
    /// Security-scoped bookmark for the picked folder (optional for legacy entries).
    public var bookmarkData: Data?
    /// Last time this source finished a full Backup/Sync with zero failed files
    /// (Mac #44 parity). `nil` until the first clean run; cancel/fail never stamps.
    public var lastFullSyncAt: Date?
    /// Vault this source backs up into (`VaultProfile.id`). nil = sources from
    /// single-vault builds: they go to vault #1 (see `BackupDestinations`).
    public var destinationVaultID: String?

    /// Platforms alias for the vault folder label (Android `displayName`).
    public var displayName: String {
        get { vaultFolderName }
        set { vaultFolderName = newValue.isEmpty ? "Backup" : newValue }
    }

    public init(
        id: String = UUID().uuidString,
        path: String,
        vaultFolderName: String? = nil,
        displayName: String? = nil,
        addedAt: Date = Date(),
        bookmarkData: Data? = nil,
        lastFullSyncAt: Date? = nil,
        destinationVaultID: String? = nil
    ) {
        self.id = id
        self.path = path
        let name = displayName ?? vaultFolderName ?? URL(fileURLWithPath: path).lastPathComponent
        self.vaultFolderName = name.isEmpty ? "Backup" : name
        self.addedAt = addedAt
        self.bookmarkData = bookmarkData
        self.lastFullSyncAt = lastFullSyncAt
        self.destinationVaultID = destinationVaultID
    }

    enum CodingKeys: String, CodingKey {
        case id, path, vaultFolderName, addedAt, bookmarkData, lastFullSyncAt, destinationVaultID
        case displayName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        if let v = try c.decodeIfPresent(String.self, forKey: .vaultFolderName), !v.isEmpty {
            vaultFolderName = v
        } else if let d = try c.decodeIfPresent(String.self, forKey: .displayName), !d.isEmpty {
            vaultFolderName = d
        } else {
            let fallback = URL(fileURLWithPath: path).lastPathComponent
            vaultFolderName = fallback.isEmpty ? "Backup" : fallback
        }
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        bookmarkData = try c.decodeIfPresent(Data.self, forKey: .bookmarkData)
        lastFullSyncAt = try c.decodeIfPresent(Date.self, forKey: .lastFullSyncAt)
        destinationVaultID = try c.decodeIfPresent(String.self, forKey: .destinationVaultID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(path, forKey: .path)
        try c.encode(vaultFolderName, forKey: .vaultFolderName)
        try c.encode(vaultFolderName, forKey: .displayName)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(bookmarkData, forKey: .bookmarkData)
        try c.encodeIfPresent(lastFullSyncAt, forKey: .lastFullSyncAt)
        try c.encodeIfPresent(destinationVaultID, forKey: .destinationVaultID)
    }
}

public struct BackupSourcesStore: Codable, Equatable, Sendable {
    public var sources: [BackupSource]

    public init(sources: [BackupSource]) {
        self.sources = sources
    }

    public static let empty = BackupSourcesStore(sources: [])

    private static var fileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
            .appendingPathComponent("backup-sources.json")
    }

    public static func load() -> BackupSourcesStore {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let store = try? JSONDecoder().decode(BackupSourcesStore.self, from: data)
        else {
            return .empty
        }
        return store
    }

    public func save() throws {
        guard let url = Self.fileURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// Soft-warn on nested overlap; still persists the add (Platforms consensus).
    /// Returns `(source, alreadyListed, softWarn)`.
    public mutating func addSource(
        path: String,
        displayName: String? = nil,
        bookmarkData: Data? = nil,
        destinationVaultID: String? = nil
    ) -> (source: BackupSource, alreadyListed: Bool, softWarn: String?) {
        let candidateResolved = (try? BackupPathOverlap.resolve(path)) ?? path
        // The same folder may back up into several vaults: one entry per (folder, vault).
        if let existing = sources.first(where: {
            ((try? BackupPathOverlap.resolve($0.path)) ?? $0.path) == candidateResolved
                && $0.destinationVaultID == destinationVaultID
        }) {
            return (existing, true, nil)
        }
        let candidate = BackupSource(
            path: path,
            displayName: displayName,
            bookmarkData: bookmarkData,
            destinationVaultID: destinationVaultID
        )
        let warn = BackupPathOverlap.softWarnOnAdd(existing: sources, candidatePath: path)
        sources.append(candidate)
        return (candidate, false, warn)
    }

    /// Stamp `lastFullSyncAt` for one source after a clean full run. Returns false if unknown id.
    @discardableResult
    public mutating func markFullSync(id: String, at date: Date = Date()) -> Bool {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return false }
        sources[index].lastFullSyncAt = date
        return true
    }

    /// Source whose (resolved) path matches `path`, if any.
    public func source(matchingPath path: String, destinationVaultID: String? = nil) -> BackupSource? {
        let resolved = (try? BackupPathOverlap.resolve(path)) ?? path
        return sources.first {
            ((try? BackupPathOverlap.resolve($0.path)) ?? $0.path) == resolved
                && (destinationVaultID == nil || $0.destinationVaultID == destinationVaultID)
        }
    }

    /// Give sources saved by single-vault builds (no destination) an explicit one.
    /// Returns true when anything changed.
    @discardableResult
    public mutating func assignMissingDestinations(to vaultID: String) -> Bool {
        var changed = false
        for i in sources.indices where sources[i].destinationVaultID == nil {
            sources[i].destinationVaultID = vaultID
            changed = true
        }
        return changed
    }

    public mutating func removeSource(id: String) {
        sources.removeAll { $0.id == id }
    }
}
