import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// macOS 1.2.3 parity: multiple vaults + migration, Create New Vault, Back Up Vault Key,
/// plain-language S3 errors.
final class ParityTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cm-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private var storeURL: URL { tmp.appendingPathComponent("vaults.json") }

    private func legacySettings() -> VaultSettings {
        VaultSettings(endpoint: "https://truenas.example:9000", region: "us-east-1", bucket: "vault", prefix: "p", accessKey: "AK", autoReconnect: true)
    }

    // MARK: Migration

    func testMigratesSingleVaultSettingsToVaultOneWithLegacyKeychainNames() throws {
        let legacy = legacySettings()
        let result = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { legacy }, newID: { "id-1" })
        XCTAssertEqual(result.outcome, .migratedLegacyVault)
        XCTAssertEqual(result.store.profiles.count, 1)
        let first = try XCTUnwrap(result.store.profiles.first)
        XCTAssertTrue(first.usesLegacyStorage)
        XCTAssertEqual(first.name, "CryptoMako")
        XCTAssertNil(first.domainIdentifier)
        // Settings carried over unchanged (prefix normalized on save as before).
        XCTAssertEqual(first.settings.endpoint, legacy.endpoint)
        XCTAssertEqual(first.settings.bucket, "vault")
        XCTAssertEqual(first.settings.normalizedPrefix, "p/")
        XCTAssertEqual(first.settings.accessKey, "AK")
        XCTAssertTrue(first.settings.autoReconnect)
        // Same Keychain items the single-vault build used: nothing to move.
        XCTAssertEqual(first.secretKeyAccount, AppIdentifiers.secretKeyAccount)
        XCTAssertEqual(first.passwordAccount, AppIdentifiers.passwordAccount)
        // Persisted and read back identically.
        XCTAssertEqual(VaultProfilesStore.load(from: storeURL), result.store)
    }

    func testMigrationIsIdempotent() throws {
        let legacy = legacySettings()
        let one = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { legacy }, newID: { "id-1" })
        let two = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { legacy }, newID: { "id-2" })
        XCTAssertEqual(two.outcome, .alreadyMigrated)
        XCTAssertEqual(two.store, one.store)
        XCTAssertEqual(two.store.profiles.map(\.id), ["id-1"])
    }

    func testFreshInstallHasNoVaults() throws {
        let result = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { nil })
        XCTAssertEqual(result.outcome, .freshInstall)
        XCTAssertTrue(result.store.profiles.isEmpty)
        // An all-default legacy struct is not a vault either.
        try FileManager.default.removeItem(at: storeURL)
        let defaults = try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { VaultSettings() })
        XCTAssertEqual(defaults.outcome, .freshInstall)
    }

    func testUnreadableStoreFailsLoudlyKeepsACopyAndNeverOverwrites() throws {
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: storeURL)
        let legacy = legacySettings()
        XCTAssertThrowsError(try VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { legacy })) { error in
            let unreadable = error as? VaultProfilesStore.UnreadableStoreError
            XCTAssertNotNil(unreadable)
            XCTAssertNotNil(unreadable?.backupURL)
            XCTAssertTrue(unreadable?.localizedDescription.contains("vaults.json") == true)
        }
        XCTAssertEqual(try Data(contentsOf: storeURL), garbage, "never overwritten or replaced by a fallback")
        // A second attempt doesn't pile up copies of the same bytes.
        _ = try? VaultProfilesStore.loadOrMigrate(storeURL: storeURL, legacySettings: { legacy })
        let aside = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix("vaults.json.unreadable-") }
        XCTAssertEqual(aside.count, 1, "the unreadable file is kept for inspection")

        // Start Over is the explicit recovery: copy kept, new list built.
        let fresh = try VaultProfilesStore.startOver(storeURL: storeURL, legacySettings: { legacy })
        XCTAssertEqual(fresh.store.profiles.count, 1)
        XCTAssertEqual(VaultProfilesStore.load(from: storeURL), fresh.store)
        let asideAfter = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix("vaults.json.unreadable-") }
        XCTAssertEqual(asideAfter.count, 1)
    }

    func testNewVaultsUseSuffixedKeychainAccounts() {
        let p = VaultProfile(id: "abc", name: "Two", settings: legacySettings())
        XCTAssertEqual(p.secretKeyAccount, "s3-secret-key.abc")
        XCTAssertEqual(p.passwordAccount, "vault-password.abc")
        XCTAssertNotEqual(p.secretKeyAccount, AppIdentifiers.secretKeyAccount)
    }

    func testProfileDecodesAndRoundTripsThroughDisk() throws {
        var store = VaultProfilesStore()
        store.upsert(VaultProfile(id: "a", name: "A", settings: legacySettings(), domainIdentifier: "cryptomako.ios.jti-a"))
        store.upsert(VaultProfile(id: "b", name: "B", settings: VaultSettings(storageMode: .local, localVaultPath: "/x")))
        try store.save(to: storeURL)
        XCTAssertEqual(VaultProfilesStore.load(from: storeURL), store)
        store.upsert(VaultProfile(id: "a", name: "A renamed", settings: legacySettings()))
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(store.profile(id: "a")?.name, "A renamed")
        store.remove(id: "a")
        XCTAssertNil(store.profile(id: "a"))
    }

    // MARK: Domains (one Files location per vault)

    func testDomainResolution() throws {
        XCTAssertEqual(VaultProfilesStore.resolve(domainIdentifier: "cryptomako.ios.x", storeURL: storeURL), .legacyUnmigrated)

        let legacy = VaultProfile(id: "L", name: "CryptoMako", settings: legacySettings(), usesLegacyStorage: true)
        let other = VaultProfile(id: "O", name: "Other", settings: legacySettings(), domainIdentifier: "cryptomako.ios.jti-o")
        var store = VaultProfilesStore(profiles: [legacy, other])
        try store.save(to: storeURL)
        XCTAssertEqual(VaultProfilesStore.resolve(domainIdentifier: "cryptomako.ios.jti-o", storeURL: storeURL), .profile(other))
        // Legacy vault claims the old build's domain before its identifier is recorded.
        XCTAssertEqual(VaultProfilesStore.resolve(domainIdentifier: "cryptomako.ios.old", storeURL: storeURL), .profile(legacy))
        XCTAssertEqual(VaultProfilesStore.resolve(domainIdentifier: "something.else", storeURL: storeURL), .orphan)

        // Once the legacy vault has its domain, unknown domains are orphans (fail closed).
        store.profiles[0].domainIdentifier = "cryptomako.ios.jti-l"
        try store.save(to: storeURL)
        XCTAssertEqual(VaultProfilesStore.resolve(domainIdentifier: "cryptomako.ios.old", storeURL: storeURL), .orphan)
        XCTAssertEqual(store.owner(ofDomainIdentifier: "cryptomako.ios.jti-o", except: "L")?.id, "O")
        XCTAssertNil(store.owner(ofDomainIdentifier: "cryptomako.ios.jti-o", except: "O"))
    }

    func testAdoptLegacyDomainOnlyWhenUnambiguous() {
        let legacy = VaultProfile(id: "L", name: "CryptoMako", settings: legacySettings(), usesLegacyStorage: true)
        let other = VaultProfile(id: "O", name: "Other", settings: legacySettings(), domainIdentifier: "cryptomako.ios.o")
        var store = VaultProfilesStore(profiles: [legacy, other])
        XCTAssertFalse(store.adoptLegacyDomain(registeredDomainIDs: ["cryptomako.ios.a", "cryptomako.ios.b"]))
        XCTAssertTrue(store.adoptLegacyDomain(registeredDomainIDs: ["cryptomako.ios.o", "cryptomako.ios.a", "other.x"]))
        XCTAssertEqual(store.legacyProfile?.domainIdentifier, "cryptomako.ios.a")
        XCTAssertFalse(store.adoptLegacyDomain(registeredDomainIDs: ["cryptomako.ios.c"]))
    }

    // MARK: Names

    func testVaultNameRules() {
        XCTAssertNil(VaultDisplayName.problem("Photos (2026)", others: []))
        XCTAssertEqual(VaultDisplayName.problem("  ", others: []), .empty)
        XCTAssertEqual(VaultDisplayName.problem(".hidden", others: []), .leadingDot)
        XCTAssertEqual(VaultDisplayName.problem("a/b", others: []), .disallowedCharacter("/"))
        XCTAssertEqual(VaultDisplayName.problem(String(repeating: "x", count: 41), others: []), .tooLong)
        XCTAssertEqual(VaultDisplayName.problem("my vault", others: ["MyVault"]), .duplicate("MyVault"))
        XCTAssertEqual(VaultDisplayName.suggested(for: legacySettings(), others: []), "vault-p")
        XCTAssertEqual(VaultDisplayName.suggested(for: legacySettings(), others: ["vault-p"]), "vault-p 2")
        XCTAssertEqual(VaultDisplayName.suggested(for: VaultSettings(), others: []), "Vault")
    }

    // MARK: Backup destinations

    func testBackupSourcesWithoutDestinationGoToVaultOneAndMissingAreSkipped() throws {
        let legacy = VaultProfile(id: "L", name: "CryptoMako", settings: legacySettings(), usesLegacyStorage: true)
        let two = VaultProfile(id: "T", name: "Two", settings: legacySettings())
        let store = VaultProfilesStore(profiles: [two, legacy])

        // A source saved by build 104 has no destinationVaultID.
        let oldJSON = #"{"id":"s1","path":"/tmp/a","vaultFolderName":"a","addedAt":0}"#
        let old = try JSONDecoder().decode(BackupSource.self, from: Data(oldJSON.utf8))
        XCTAssertNil(old.destinationVaultID)
        XCTAssertEqual(BackupDestinations.resolve(old, store: store), .vault("L"))

        let toTwo = BackupSource(path: "/tmp/b", destinationVaultID: "T")
        let gone = BackupSource(path: "/tmp/c", destinationVaultID: "removed")
        XCTAssertEqual(BackupDestinations.resolve(gone, store: store), .missing("removed"))
        XCTAssertEqual(BackupDestinations.missingDestination([old, toTwo, gone], store: store).map(\.path), ["/tmp/c"])
        XCTAssertEqual(BackupDestinations.sources(for: "T", in: [old, toTwo, gone], store: store).map(\.path), ["/tmp/b"])
        XCTAssertEqual(BackupDestinations.resolve(old, store: VaultProfilesStore()), .noVaults)

        // Round-trips the new field.
        let data = try JSONEncoder().encode(toTwo)
        XCTAssertEqual(try JSONDecoder().decode(BackupSource.self, from: data).destinationVaultID, "T")
    }

    func testSameFolderCanBackUpIntoTwoVaults() {
        var sources = BackupSourcesStore(sources: [BackupSource(path: "/tmp/photos")])
        XCTAssertTrue(sources.assignMissingDestinations(to: "L"))
        XCTAssertFalse(sources.assignMissingDestinations(to: "L"))
        let again = sources.addSource(path: "/tmp/photos", destinationVaultID: "L")
        XCTAssertTrue(again.alreadyListed)
        let other = sources.addSource(path: "/tmp/photos", destinationVaultID: "T")
        XCTAssertFalse(other.alreadyListed)
        XCTAssertEqual(sources.sources.count, 2)
        XCTAssertEqual(sources.source(matchingPath: "/tmp/photos", destinationVaultID: "T")?.id, other.source.id)
    }

    // MARK: Create New Vault

    private var location: VaultLocation { .local(prefix: "") }

    func testCreateNewVaultWritesAStandardFormat8VaultThatUnlocksAndRoundTrips() async throws {
        let store = InMemoryStore(objects: [:])
        let probe0 = try await VaultCreator.probe(store: store, location: location)
        XCTAssertEqual(probe0, .empty)

        let session = try await VaultCreator.create(store: store, location: location, passphrase: "correct horse battery")
        XCTAssertEqual(session.config.format, 8)
        XCTAssertNotNil(store.objects["masterkey.cryptomator"])
        XCTAssertNotNil(store.objects["vault.cryptomator"])
        XCTAssertEqual(store.objects.keys.filter { $0.hasPrefix("d/") && $0.hasSuffix("/dirid.c9r") }.count, 1)
        XCTAssertTrue(store.objects.keys.allSatisfy { !$0.contains(VaultCreator.writeCheckPrefix) }, "write check cleans up")
        // scrypt params stay inside the unlock cap.
        XCTAssertNoThrow(try MasterkeyScryptLimits.validate(masterkeyFileData: store.objects["masterkey.cryptomator"]!))

        // Opens again from scratch, and file contents round-trip with ciphertext names.
        let reopened = try await VaultSession.unlock(location: location, passphrase: "correct horse battery", store: store)
        let src = tmp.appendingPathComponent("hello.txt")
        try Data("hi there".utf8).write(to: src)
        _ = try await reopened.createOrOverwriteFile(parentDirId: "", cleartextName: "hello.txt", contentsURL: src)
        let back = try await reopened.cat(cleartextPath: "/hello.txt")
        XCTAssertEqual(String(decoding: back, as: UTF8.self), "hi there")
        XCTAssertFalse(store.objects.keys.contains { $0.contains("hello") }, "bucket never sees cleartext names")

        do {
            _ = try await VaultSession.unlock(location: location, passphrase: "wrong password", store: store)
            XCTFail("wrong password must fail")
        } catch {}

        let probe1 = try await VaultCreator.probe(store: store, location: location)
        XCTAssertEqual(probe1, .existingVault)
    }

    func testCreateNeverOverwritesExistingFiles() async throws {
        let store = InMemoryStore(objects: ["masterkey.cryptomator": Data("x".utf8)])
        let probe = try await VaultCreator.probe(store: store, location: location)
        XCTAssertEqual(probe, .partialVault(["masterkey.cryptomator"]))
        do {
            _ = try await VaultCreator.create(store: store, location: location, passphrase: "longenough")
            XCTFail("must refuse")
        } catch let error as VaultCreator.CreateError {
            XCTAssertEqual(error, .notEmpty(["masterkey.cryptomator"]))
        }
        XCTAssertEqual(store.objects["masterkey.cryptomator"], Data("x".utf8))
        XCTAssertEqual(store.objects.count, 1)
    }

    func testWriteCheckFailsBeforeAnyVaultFileIsWritten() async throws {
        let store = ReadOnlyStore()
        do {
            _ = try await VaultCreator.create(store: store, location: location, passphrase: "longenough")
            XCTFail("read-only key must fail the write check")
        } catch let error as VaultCreator.CreateError {
            guard case .notWritable(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("isn't allowed to write"), why)
        }
        XCTAssertTrue(store.puts.allSatisfy { $0.contains(VaultCreator.writeCheckPrefix) }, "only the test file was attempted")
    }

    func testPasswordRules() {
        XCTAssertNotNil(VaultCreator.passwordProblem("short", confirm: "short"))
        XCTAssertNotNil(VaultCreator.passwordProblem("longenough", confirm: "different1"))
        XCTAssertNil(VaultCreator.passwordProblem("longenough", confirm: "longenough"))
        XCTAssertEqual(PasswordStrength.evaluate("abc"), .tooShort)
        XCTAssertEqual(PasswordStrength.evaluate("aaaaaaaaaaaa"), .weak)
        XCTAssertEqual(PasswordStrength.evaluate("correct horse battery staple"), .strong)
    }

    // MARK: Back Up Vault Key

    func testBackUpVaultKeyCopiesBothFilesByteForByteWithPrivatePermissions() async throws {
        let store = InMemoryStore(objects: [:])
        _ = try await VaultCreator.create(store: store, location: location, passphrase: "longenough")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let folder = try await VaultKeyBackup.write(store: store, location: location, vaultName: "My/Vault", into: tmp, now: date)
        XCTAssertTrue(folder.lastPathComponent.hasPrefix("CryptoMako-My-Vault-key-backup-"))
        for name in VaultKeyBackup.fileNames {
            let url = folder.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: url), store.objects[name])
            let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(perms?.intValue, 0o600)
        }
        // Never overwrites an earlier backup.
        let second = try await VaultKeyBackup.write(store: store, location: location, vaultName: "My/Vault", into: tmp, now: date)
        XCTAssertNotEqual(second, folder)
        XCTAssertTrue(second.lastPathComponent.hasSuffix(" 2"))
    }

    func testBackUpVaultKeyFailsCleanlyWhenFilesAreMissing() async throws {
        let store = InMemoryStore(objects: [:])
        do {
            _ = try await VaultKeyBackup.write(store: store, location: location, vaultName: "V", into: tmp)
            XCTFail("must fail")
        } catch let error as VaultKeyBackup.BackupError {
            XCTAssertEqual(error, .missing("masterkey.cryptomator"))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tmp.path).isEmpty, "nothing half-written")
    }

    // MARK: Plain-language S3 errors

    func testExplainsReadOnlyKeyOnPut() {
        let error = ObjectStoreError.accessDenied("access denied for p/masterkey.cryptomator (HTTP 403, PUT) AccessDenied: Access Denied.")
        let text = S3ErrorExplainer.humanReadable(error, bucket: "vault")
        XCTAssertTrue(text.contains("can read bucket “vault” but isn't allowed to write"), text)
        XCTAssertTrue(text.contains("readwrite policy"), text)
    }

    func testExplainsCommonS3Codes() {
        func explain(_ message: String) -> String {
            S3ErrorExplainer.humanReadable(ObjectStoreError.accessDenied(message), bucket: "vault")
        }
        XCTAssertTrue(explain("access denied for vault.cryptomator (HTTP 403, GET) SignatureDoesNotMatch: x").contains("secret key doesn't match"))
        XCTAssertTrue(explain("access denied for vault.cryptomator (HTTP 403, GET) InvalidAccessKeyId: x").contains("doesn't recognize this access key"))
        XCTAssertTrue(explain("access denied for vault.cryptomator (HTTP 403, GET) RequestTimeTooSkewed: x").contains("device's clock"))
        XCTAssertTrue(explain("access denied for vault.cryptomator (HTTP 403, DELETE) AccessDenied: x").contains("isn't allowed to delete"))
        XCTAssertTrue(explain("access denied for vault.cryptomator (HTTP 403, HEAD)").contains("isn't allowed to read"))
        let missingBucket = S3ErrorExplainer.humanReadable(ObjectStoreError.transport("HTTP 404 for vault.cryptomator (GET) NoSuchBucket: gone"), bucket: "vault")
        XCTAssertTrue(missingBucket.contains("doesn't exist"), missingBucket)
        // Non-S3 errors keep their own text.
        XCTAssertEqual(S3ErrorExplainer.humanReadable(ObjectStoreError.transport("bad endpoint"), bucket: "vault"), "bad endpoint")
    }

    func testParsesS3ErrorDocument() {
        let xml = #"<?xml version="1.0" encoding="UTF-8"?><Error><Code>NoSuchBucket</Code><Message>The specified bucket does not exist</Message><BucketName>vault</BucketName></Error>"#
        let body = S3ErrorBody.parse(Data(xml.utf8))
        XCTAssertEqual(body?.code, "NoSuchBucket")
        XCTAssertEqual(body?.bucketName, "vault")
        XCTAssertNil(S3ErrorBody.parse(Data("<html/>".utf8)))
    }
}

/// A key that can read but not write: every put fails with 403 like MinIO's readonly policy.
final class ReadOnlyStore: ObjectStore, @unchecked Sendable {
    var puts: [String] = []

    func getObject(key: String) async throws -> Data { throw ObjectStoreError.notFound(key) }
    func getObject(key: String, to fileURL: URL) async throws { throw ObjectStoreError.notFound(key) }
    func listImmediate(prefix: String) async throws -> PrefixListing { PrefixListing(objects: [], commonPrefixes: []) }
    func putObject(key: String, data: Data) async throws {
        puts.append(key)
        throw ObjectStoreError.accessDenied("access denied for \(key) (HTTP 403, PUT) AccessDenied: Access Denied.")
    }
    func deleteObject(key: String) async throws {
        throw ObjectStoreError.accessDenied("access denied for \(key) (HTTP 403, DELETE) AccessDenied: Access Denied.")
    }
}

