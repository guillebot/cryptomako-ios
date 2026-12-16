import Foundation

// MARK: - Profile

/// One vault the app knows about (macOS 1.2.x parity: `VaultProfile`). Non-secret;
/// the S3 secret key and the vault password live in the Keychain under
/// `secretKeyAccount` / `passwordAccount` (AfterFirstUnlockThisDeviceOnly).
///
/// The vault migrated from a single-vault install (build ≤ 104) keeps the exact
/// legacy Keychain account names (`s3-secret-key`, `vault-password`) and keeps
/// mirroring its settings into the legacy `settings.json`, so upgrading moves and
/// deletes nothing. Every other vault gets `.<vaultID>` suffixed accounts.
public struct VaultProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// Name shown in the vault list and as the Files location name. See `VaultDisplayName`.
    public var name: String
    public var settings: VaultSettings
    /// `cryptomako.ios.<jti>` once known (first unlock, or adopted from the domain an
    /// older build registered). The File Provider extension finds its vault by this.
    public var domainIdentifier: String?
    /// True only for the vault migrated from the single-vault settings.
    public var usesLegacyStorage: Bool
    public var addedAt: Date
    /// Optional name of this vault's Files location (cross-platform key finderName).
    /// nil = default, see filesName. Display only: the domain identifier never changes.
    public var finderName: String?
    /// "Keep in Files after CryptoMako closes". nil = on (the behavior before 106).
    public var keepInFilesWhenAppCloses: Bool?
    /// "Leave no traces when locked". nil/false = off.
    public var leaveNoTracesWhenLocked: Bool?
    /// Keys from a newer build, kept so saving here doesn't drop them.
    public var extraFields: [String: JSONValue] = [:]

    public init(
        id: String = UUID().uuidString,
        name: String,
        settings: VaultSettings,
        domainIdentifier: String? = nil,
        usesLegacyStorage: Bool = false,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        var normalized = settings
        normalized.normalizeForSave() // in-memory == on-disk (prefix gets its trailing "/")
        self.settings = normalized
        self.domainIdentifier = domainIdentifier
        self.usesLegacyStorage = usesLegacyStorage
        // Whole seconds: vaults.json stores ISO 8601, so in-memory == on-disk.
        self.addedAt = Date(timeIntervalSince1970: addedAt.timeIntervalSince1970.rounded(.down))
    }

    /// Files location name: finderName, else "CryptoMako - <vault name>"; the vault
    /// migrated from a single-vault install (named "CryptoMako") becomes "CryptoMako - Vault".
    public var filesName: String {
        if let custom = finderName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        return Self.defaultFilesName(vaultName: name, legacy: usesLegacyStorage)
    }

    public static func defaultFilesName(vaultName: String, legacy: Bool) -> String {
        let base = legacy && vaultName == VaultProfilesStore.legacyDisplayName ? "Vault" : vaultName
        return "CryptoMako - \(base)"
    }

    /// Leave no traces forces "Keep in Files after CryptoMako closes" off.
    public var staysInFilesWhenAppCloses: Bool { leavesNoTracesWhenLocked ? false : (keepInFilesWhenAppCloses ?? true) }

    public var leavesNoTracesWhenLocked: Bool { leaveNoTracesWhenLocked ?? false }

    /// Keychain account for the S3 secret key.
    public var secretKeyAccount: String {
        usesLegacyStorage ? AppIdentifiers.secretKeyAccount : "\(AppIdentifiers.secretKeyAccount).\(id)"
    }

    /// Keychain account for the vault password.
    public var passwordAccount: String {
        usesLegacyStorage ? AppIdentifiers.passwordAccount : "\(AppIdentifiers.passwordAccount).\(id)"
    }

    /// Short "bucket/prefix · host" line for the vault list.
    public var locationSummary: String {
        if settings.isLocal { return settings.localVaultPath }
        let prefix = settings.normalizedPrefix
        let host = URL(string: settings.endpoint)?.host ?? settings.endpoint
        let bucket = settings.bucket.isEmpty ? "<bucket>" : settings.bucket
        return "\(bucket)/\(prefix) · \(host)"
    }
}

// MARK: - Store (vaults.json)

public struct VaultProfilesStore: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "vaults.json"
    /// Display name the single-vault build registered its Files location with.
    public static let legacyDisplayName = "CryptoMako"
    /// Prefix of every File Provider domain identifier this app registers.
    public static let domainPrefix = "cryptomako.ios."

    public var version: Int
    public var profiles: [VaultProfile]
    /// Top-level keys from a newer build, kept on save.
    public var extraFields: [String: JSONValue] = [:]

    public init(version: Int = VaultProfilesStore.currentVersion, profiles: [VaultProfile] = []) {
        self.version = version
        self.profiles = profiles
    }

    public static var defaultURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppIdentifiers.appGroup)?
            .appendingPathComponent(fileName)
    }

    // MARK: IO

    /// nil when the file is missing or unreadable (pre-migration).
    public static func load(from url: URL? = defaultURL) -> VaultProfilesStore? {
        if case .loaded(let store) = read(from: url) { return store }
        return nil
    }

    public enum ReadResult: Equatable, Sendable {
        case missing
        case loaded(VaultProfilesStore)
        /// The file exists but can't be decoded (damaged, or from an incompatible build).
        case unreadable(String)
    }

    public static func read(from url: URL? = defaultURL) -> ReadResult {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: data))
        } catch {
            return .unreadable(String(describing: error))
        }
    }

    /// vaults.json exists but can't be read. Nothing was changed; a copy was saved.
    public struct UnreadableStoreError: Error, LocalizedError, Equatable {
        public var backupURL: URL?
        public var detail: String

        public var errorDescription: String? {
            var text = "CryptoMako can't read its vault list (vaults.json), so it isn't showing any vaults and won't change the file."
            if let backupURL {
                text += " A copy was saved as \(backupURL.lastPathComponent)."
            }
            text += " Your vaults in the buckets are untouched."
            return text
        }
    }

    /// Copies an unreadable vaults.json next to itself once (same content = same copy).
    @discardableResult
    public static func backUpUnreadable(at url: URL, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dir = url.deletingLastPathComponent()
        let existing = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        if let same = existing.first(where: { $0.lastPathComponent.hasPrefix("\(fileName).unreadable-") && (try? Data(contentsOf: $0)) == data }) {
            return same
        }
        let backup = dir.appendingPathComponent("\(fileName).unreadable-\(Int(now.timeIntervalSince1970))")
        do {
            try data.write(to: backup, options: .withoutOverwriting)
            return backup
        } catch {
            return nil
        }
    }

    /// Recovery the user chose: keep the backup, move the unreadable file out of the
    /// way and start again (migrating single-vault settings if there are any).
    public static func startOver(
        storeURL: URL? = defaultURL,
        legacySettings: () -> VaultSettings? = { VaultSettings.load() },
        newID: () -> String = { UUID().uuidString },
        now: Date = Date()
    ) throws -> (store: VaultProfilesStore, outcome: MigrationOutcome) {
        guard let storeURL else { throw CocoaError(.fileNoSuchFile) }
        if case .unreadable = read(from: storeURL) {
            guard backUpUnreadable(at: storeURL, now: now) != nil else { throw CocoaError(.fileWriteUnknown) }
            try FileManager.default.removeItem(at: storeURL)
        }
        return try loadOrMigrate(storeURL: storeURL, legacySettings: legacySettings, newID: newID, now: now)
    }

    /// Atomic write, then read back and compare before reporting success.
    public func save(to url: URL? = defaultURL) throws {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder.vaultProfiles.encode(self)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let intended = try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: data)
        guard let back = Self.load(from: url), back == intended else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: Migration

    public enum MigrationOutcome: Equatable, Sendable {
        /// vaults.json already existed and decoded; nothing written.
        case alreadyMigrated
        /// Created vault #1 from the single-vault settings.
        case migratedLegacyVault
        /// No legacy settings either: fresh install with zero vaults.
        case freshInstall
    }

    /// Idempotent and crash-safe. Never deletes or rewrites any legacy file or
    /// Keychain item: the migrated vault #1 keeps using the legacy settings and
    /// Keychain accounts in place, so a crash at any point leaves the old build's
    /// data intact and the next launch simply redoes this step.
    public static func loadOrMigrate(
        storeURL: URL? = defaultURL,
        legacySettings: () -> VaultSettings? = { VaultSettings.load() },
        newID: () -> String = { UUID().uuidString },
        now: Date = Date()
    ) throws -> (store: VaultProfilesStore, outcome: MigrationOutcome) {
        guard let storeURL else { throw CocoaError(.fileNoSuchFile) }
        switch read(from: storeURL) {
        case .loaded(let existing):
            return (existing, .alreadyMigrated)
        case .unreadable(let detail):
            // Fail loudly: never fall back to other settings and never overwrite it.
            throw UnreadableStoreError(backupURL: backUpUnreadable(at: storeURL, now: now), detail: detail)
        case .missing:
            break
        }
        guard let legacy = legacySettings(), legacy.hasAnyConnectionValue else {
            let empty = VaultProfilesStore()
            try empty.save(to: storeURL)
            return (empty, .freshInstall)
        }
        let first = VaultProfile(
            id: newID(),
            name: legacyDisplayName,
            settings: legacy,
            domainIdentifier: nil,
            usesLegacyStorage: true,
            addedAt: now
        )
        let store = VaultProfilesStore(profiles: [first])
        try store.save(to: storeURL)
        return (store, .migratedLegacyVault)
    }

    // MARK: Lookup

    public func profile(id: String?) -> VaultProfile? {
        guard let id else { return nil }
        return profiles.first { $0.id == id }
    }

    public var legacyProfile: VaultProfile? {
        profiles.first { $0.usesLegacyStorage }
    }

    /// The vault a File Provider domain serves. The legacy vault also claims a
    /// domain before its identifier is recorded (older builds registered
    /// `cryptomako.ios.<jti>` before vaults.json existed). nil = orphan: fail closed.
    public func profile(forDomainIdentifier domainID: String) -> VaultProfile? {
        if let exact = profiles.first(where: { $0.domainIdentifier == domainID }) {
            return exact
        }
        if let legacy = legacyProfile, legacy.domainIdentifier == nil,
           domainID.hasPrefix(Self.domainPrefix)
        {
            return legacy
        }
        return nil
    }

    /// Extension-side resolution. Without vaults.json (app not yet launched after the
    /// upgrade) the only possible vault is the single legacy one.
    public enum DomainResolution: Equatable, Sendable {
        case profile(VaultProfile)
        /// No vaults.json yet: use the legacy settings and Keychain accounts.
        case legacyUnmigrated
        /// vaults.json exists but no vault claims this domain: fail closed.
        case orphan
        /// vaults.json exists but can't be read: fail closed (never fall back to legacy).
        case unreadable
    }

    public static func resolve(domainIdentifier domainID: String, storeURL: URL? = defaultURL) -> DomainResolution {
        let store: VaultProfilesStore
        switch read(from: storeURL) {
        case .missing: return .legacyUnmigrated
        case .unreadable: return .unreadable
        case .loaded(let loaded): store = loaded
        }
        if let p = store.profile(forDomainIdentifier: domainID) { return .profile(p) }
        return .orphan
    }

    /// Adopt the domain an older build registered for the migrated vault, so it keeps
    /// the same identifier. Only when exactly one unclaimed app domain exists.
    @discardableResult
    public mutating func adoptLegacyDomain(registeredDomainIDs: [String]) -> Bool {
        guard let idx = profiles.firstIndex(where: { $0.usesLegacyStorage && $0.domainIdentifier == nil }) else {
            return false
        }
        let claimed = Set(profiles.compactMap(\.domainIdentifier))
        let candidates = registeredDomainIDs.filter { $0.hasPrefix(Self.domainPrefix) && !claimed.contains($0) }
        guard candidates.count == 1, let id = candidates.first else { return false }
        profiles[idx].domainIdentifier = id
        return true
    }

    /// File Provider domain identifier for a vault with this jti (nil: local vaults and
    /// vaults without a jti get no Files location).
    public static func filesDomainIdentifier(jti: String?, isLocal: Bool) -> String? {
        guard !isLocal, let jti, !jti.isEmpty else { return nil }
        return AppIdentifiers.domainIdentifier(jti: jti)
    }

    /// Add / import guard: the vault already on this device that a newly opened vault
    /// would duplicate, whether that vault is locked or unlocked right now. Same Files
    /// domain (same jti), or, for an S3 vault whose domain isn't recorded yet, the same
    /// endpoint, bucket and prefix. A match means nothing may be saved or registered.
    public func existingVault(domainIdentifier: String?, settings: VaultSettings) -> VaultProfile? {
        if let domainIdentifier, let same = profiles.first(where: { $0.domainIdentifier == domainIdentifier }) {
            return same
        }
        guard !settings.isLocal else { return nil }
        let key = Self.remoteLocationKey(settings)
        return profiles.first {
            $0.domainIdentifier == nil && !$0.settings.isLocal && Self.remoteLocationKey($0.settings) == key
        }
    }

    static func remoteLocationKey(_ settings: VaultSettings) -> String {
        let trimmed = settings.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        var endpoint = trimmed.lowercased()
        if let url = URL(string: trimmed), let host = url.host {
            let scheme = (url.scheme ?? "https").lowercased()
            let port = url.port ?? (scheme == "http" ? 80 : 443)
            endpoint = scheme + "://" + host.lowercased() + ":" + String(port)
        }
        return endpoint + "|" + settings.bucket + "|" + settings.normalizedPrefix
    }

    /// Which vault owns `domainID` other than `exceptVaultID` (duplicate-vault guard).
    public func owner(ofDomainIdentifier domainID: String, except exceptVaultID: String) -> VaultProfile? {
        profiles.first { $0.id != exceptVaultID && $0.domainIdentifier == domainID }
    }

    /// Insert or replace by id.
    public mutating func upsert(_ input: VaultProfile) {
        var profile = input
        profile.settings.normalizeForSave()
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
    }

    public mutating func remove(id: String) {
        profiles.removeAll { $0.id == id }
    }
}

extension VaultSettings {
    /// True when a legacy file holds something worth migrating (not an all-default struct).
    public var hasAnyConnectionValue: Bool {
        !endpoint.isEmpty || !bucket.isEmpty || !accessKey.isEmpty || !localVaultPath.isEmpty || !prefix.isEmpty
    }
}

extension JSONEncoder {
    static var vaultProfiles: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

extension JSONDecoder {
    static var vaultProfiles: JSONDecoder {
        let d = JSONDecoder()
        // ISO 8601 with or without fractional seconds (other builds may write either).
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            let plain = ISO8601DateFormatter()
            if let date = plain.date(from: text) { return date }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an ISO 8601 date: \(text)")
        }
        return d
    }
}

// MARK: - Name rules

/// Rules for a vault's name (vault list and Files location name). Same rules as the
/// macOS Finder name (`VaultFinderName`), so names stay portable between platforms.
public enum VaultDisplayName {
    public static let maxLength = 40

    public enum Problem: Equatable, Sendable, CustomStringConvertible {
        case empty
        case tooLong
        case leadingDot
        case disallowedCharacter(Character)
        case duplicate(String)

        public var description: String {
            switch self {
            case .empty: return "Enter a name."
            case .tooLong: return "Use at most \(VaultDisplayName.maxLength) characters."
            case .leadingDot: return "The name can't start with a dot."
            case .disallowedCharacter(let c):
                let shown = c.unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) } ? "a control character" : "“\(c)”"
                return "The name can't contain \(shown). Use letters, numbers, spaces, - _ . ( )."
            case .duplicate(let other): return "“\(other)” already uses this name."
            }
        }
    }

    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    /// Comparison key: spaces removed, case-insensitive.
    public static func key(_ name: String) -> String {
        normalize(name).replacingOccurrences(of: " ", with: "").lowercased()
    }

    public static func isAllowed(_ c: Character) -> Bool {
        if c == " " || c == "-" || c == "_" || c == "." || c == "(" || c == ")" { return true }
        return c.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            && !c.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// nil = valid. `others` are the names of every *other* vault.
    public static func problem(_ raw: String, others: [String]) -> Problem? {
        let name = normalize(raw)
        if name.isEmpty || name.replacingOccurrences(of: ".", with: "").isEmpty { return .empty }
        if name.count > maxLength { return .tooLong }
        if name.hasPrefix(".") { return .leadingDot }
        if let bad = name.first(where: { !isAllowed($0) }) { return .disallowedCharacter(bad) }
        let k = key(name)
        if let clash = others.first(where: { key($0) == k }) { return .duplicate(clash) }
        return nil
    }

    /// Default from the bucket (plus the last prefix folder), made valid and unique.
    public static func suggested(for settings: VaultSettings, others: [String]) -> String {
        var base: String
        if settings.isLocal {
            base = URL(fileURLWithPath: settings.localVaultPath).lastPathComponent
        } else {
            base = settings.bucket
            let last = settings.normalizedPrefix.split(separator: "/").last.map(String.init) ?? ""
            if !last.isEmpty { base += base.isEmpty ? last : "-\(last)" }
        }
        base = String(normalize(base).map { isAllowed($0) ? $0 : "-" })
        while base.hasPrefix(".") { base.removeFirst() }
        base = String(base.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "Vault" }
        return uniquified(base, others: others)
    }

    /// `name`, or `name 2`, `name 3`… until unique.
    public static func uniquified(_ name: String, others: [String]) -> String {
        let keys = Set(others.map(key))
        if !keys.contains(key(name)) { return name }
        var n = 2
        while true {
            let suffix = " \(n)"
            let candidate = String(name.prefix(maxLength - suffix.count)) + suffix
            if !keys.contains(key(candidate)) { return candidate }
            n += 1
        }
    }
}

// MARK: - Backup destinations

/// Which vault each Backup source goes to (macOS 1.2.0 parity).
public enum BackupDestinations {
    public enum Resolution: Equatable, Sendable {
        /// This vault (its own pick, or vault #1 for sources from builds that had none).
        case vault(String)
        /// It picked a vault that was removed: no backup until another is chosen.
        case missing(String)
        /// No vaults configured.
        case noVaults
    }

    public static func resolve(_ source: BackupSource, store: VaultProfilesStore) -> Resolution {
        if let picked = source.destinationVaultID {
            if let chosen = store.profile(id: picked) { return .vault(chosen.id) }
            return .missing(picked)
        }
        if let first = (store.legacyProfile ?? store.profiles.first)?.id { return .vault(first) }
        return .noVaults
    }

    /// Destination vault ID, or nil when it is missing / there are no vaults.
    public static func effectiveVaultID(for source: BackupSource, store: VaultProfilesStore) -> String? {
        if case .vault(let id) = resolve(source, store: store) { return id }
        return nil
    }

    /// Sources whose destination vault no longer exists (shown as a warning; never run).
    public static func missingDestination(_ sources: [BackupSource], store: VaultProfilesStore) -> [BackupSource] {
        sources.filter { if case .missing = resolve($0, store: store) { return true } else { return false } }
    }

    /// Sources that back up into `vaultID`.
    public static func sources(for vaultID: String, in sources: [BackupSource], store: VaultProfilesStore) -> [BackupSource] {
        sources.filter { effectiveVaultID(for: $0, store: store) == vaultID }
    }
}



// MARK: - Tolerant vaults.json coding

/// Any JSON value, so keys this build doesn't know (written by a newer build) survive a save.
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }
}

struct AnyCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

func unknownJSONFields(in decoder: Decoder, known: Set<String>) throws -> [String: JSONValue] {
    let c = try decoder.container(keyedBy: AnyCodingKey.self)
    var out: [String: JSONValue] = [:]
    for key in c.allKeys where !known.contains(key.stringValue) {
        out[key.stringValue] = try? c.decode(JSONValue.self, forKey: key)
    }
    return out
}

func encodeUnknownJSONFields(_ extra: [String: JSONValue], to encoder: Encoder, known: Set<String>) throws {
    guard !extra.isEmpty else { return }
    var c = encoder.container(keyedBy: AnyCodingKey.self)
    for (k, v) in extra where !known.contains(k) {
        try c.encode(v, forKey: AnyCodingKey(k))
    }
}

extension VaultProfile {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, name, settings, domainIdentifier, usesLegacyStorage, addedAt, finderName, keepInFilesWhenAppCloses, leaveNoTracesWhenLocked
    }
    static let knownKeys = Set(CodingKeys.allCases.map(\.rawValue))

    /// Only id and name are required; everything else falls back to a safe default.
    /// Dates with or without fractional seconds are accepted (see JSONDecoder.vaultProfiles).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        settings = try c.decodeIfPresent(VaultSettings.self, forKey: .settings) ?? VaultSettings()
        domainIdentifier = try c.decodeIfPresent(String.self, forKey: .domainIdentifier)
        usesLegacyStorage = try c.decodeIfPresent(Bool.self, forKey: .usesLegacyStorage) ?? false
        let added = (try? c.decodeIfPresent(Date.self, forKey: .addedAt)) ?? nil
        addedAt = Date(timeIntervalSince1970: (added ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970.rounded(.down))
        finderName = try? c.decodeIfPresent(String.self, forKey: .finderName)
        keepInFilesWhenAppCloses = try? c.decodeIfPresent(Bool.self, forKey: .keepInFilesWhenAppCloses)
        leaveNoTracesWhenLocked = try? c.decodeIfPresent(Bool.self, forKey: .leaveNoTracesWhenLocked)
        extraFields = try unknownJSONFields(in: decoder, known: Self.knownKeys)
    }

    public func encode(to encoder: Encoder) throws {
        try encodeUnknownJSONFields(extraFields, to: encoder, known: Self.knownKeys)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(settings, forKey: .settings)
        try c.encodeIfPresent(domainIdentifier, forKey: .domainIdentifier)
        try c.encode(usesLegacyStorage, forKey: .usesLegacyStorage)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(finderName, forKey: .finderName)
        try c.encodeIfPresent(keepInFilesWhenAppCloses, forKey: .keepInFilesWhenAppCloses)
        try c.encodeIfPresent(leaveNoTracesWhenLocked, forKey: .leaveNoTracesWhenLocked)
    }
}

extension VaultProfilesStore {
    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, profiles
    }
    static let knownKeys = Set(CodingKeys.allCases.map(\.rawValue))

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        profiles = try c.decodeIfPresent([VaultProfile].self, forKey: .profiles) ?? []
        extraFields = try unknownJSONFields(in: decoder, known: Self.knownKeys)
    }

    public func encode(to encoder: Encoder) throws {
        try encodeUnknownJSONFields(extraFields, to: encoder, known: Self.knownKeys)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(profiles, forKey: .profiles)
    }
}


// MARK: - Files location name

public enum FilesLocationName {
    public static let maxLength = 64

    /// nil = valid. others: the Files names of every other vault.
    public static func problem(_ raw: String, others: [String]) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Enter a name." }
        if name.count > maxLength { return "Use at most \(maxLength) characters." }
        if name.hasPrefix(".") { return "The name can't start with a dot." }
        if name.contains("/") || name.contains(":") { return "The name can't contain / or :." }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "The name can't contain control characters." }
        if others.contains(where: { $0.compare(name, options: [.caseInsensitive]) == .orderedSame }) {
            return "Another vault already uses this name in Files."
        }
        return nil
    }
}
