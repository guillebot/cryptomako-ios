import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// Coverage gaps found by scripts/coverage.sh: preferences, excludes, settings decoding,
/// error texts, explainer branches, directory index, name/key-backup helpers.
final class CoverageGapTests: XCTestCase {
    // MARK: AppPreferences

    func testPreferencesDecodeDefaultsAndLegacyFiles() throws {
        let empty = try JSONDecoder().decode(AppPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, .default)
        XCTAssertEqual(empty.backupTransferMode, .backup, "safer default: never deletes vault extras")
        let partial = try JSONDecoder().decode(AppPreferences.self, from: Data(#"{"proxyMode":"custom","proxyHost":"p","proxyPort":3128,"backupTransferMode":"sync"}"#.utf8))
        XCTAssertEqual(partial.proxyMode, .custom)
        XCTAssertEqual(partial.proxyPort, 3128)
        XCTAssertEqual(partial.backupTransferMode, .sync)
        XCTAssertEqual(partial.syncSmallPutConcurrency, AppPreferences.default.syncSmallPutConcurrency)
        let roundTrip = try JSONDecoder().decode(AppPreferences.self, from: JSONEncoder().encode(partial))
        XCTAssertEqual(roundTrip, partial)
    }

    func testPreferencesClampWorkersAndBandwidth() {
        var p = AppPreferences(syncUploadCapMbps: 0, syncSmallPutConcurrency: 0, syncMediumPutConcurrency: 999, syncLargePutConcurrency: -3)
        XCTAssertEqual(p.clampedSmallPutConcurrency, 1)
        XCTAssertEqual(p.clampedMediumPutConcurrency, 128)
        XCTAssertEqual(p.clampedLargePutConcurrency, 1)
        XCTAssertNil(p.syncUploadBytesPerSecond, "limit off = unlimited")
        p.clampSyncWorkers()
        XCTAssertEqual(p.syncSmallPutConcurrency, 1)
        XCTAssertEqual(p.syncMediumPutConcurrency, 128)
        XCTAssertEqual(p.syncLargePutConcurrency, 1)
        XCTAssertEqual(p.syncUploadCapMbps, 1)
        p.limitSyncUploadBandwidth = true
        p.syncUploadCapMbps = 8
        XCTAssertEqual(p.syncUploadBytesPerSecond, 1_000_000)
        XCTAssertNotNil(UploadBandwidthLimiter.fromPreferences(p))
        XCTAssertNil(UploadBandwidthLimiter.fromPreferences(.default))
    }

    func testProxyModes() {
        let system = URLSessionConfiguration.ephemeral
        let before = system.connectionProxyDictionary?.count
        AppPreferences(proxyMode: .system).applyProxy(to: system, password: nil)
        XCTAssertEqual(system.connectionProxyDictionary?.count, before, "system mode leaves the config alone")

        let direct = URLSessionConfiguration.ephemeral
        AppPreferences(proxyMode: .direct).applyProxy(to: direct, password: nil)
        XCTAssertEqual(direct.connectionProxyDictionary?[kCFNetworkProxiesHTTPEnable as String] as? Bool, false)

        let custom = URLSessionConfiguration.ephemeral
        AppPreferences(proxyMode: .custom, proxyHost: " proxy.local ", proxyPort: 3128, proxyUsername: "u").applyProxy(to: custom, password: "pw")
        let dict = custom.connectionProxyDictionary ?? [:]
        XCTAssertEqual(dict[kCFNetworkProxiesHTTPProxy as String] as? String, "proxy.local")
        XCTAssertEqual(dict[kCFNetworkProxiesHTTPPort as String] as? Int, 3128)
        XCTAssertEqual(dict[kCFProxyUsernameKey as String] as? String, "u")

        let invalid = URLSessionConfiguration.ephemeral
        AppPreferences(proxyMode: .custom, proxyHost: "", proxyPort: 70000).applyProxy(to: invalid, password: nil)
        XCTAssertNil(invalid.connectionProxyDictionary?[kCFNetworkProxiesHTTPProxy as String], "bad host/port is ignored, not half-applied")
    }

    func testBandwidthLimiterPacesAndUnlimitedIsInstant() async {
        let fast = UploadBandwidthLimiter(bytesPerSecond: 0)
        let t0 = Date()
        await fast.acquire(10_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.1)

        let slow = UploadBandwidthLimiter(bytesPerSecond: 100_000) // 1 s burst budget
        await slow.acquire(100_000) // uses the burst
        let t1 = Date()
        await slow.acquire(30_000)
        XCTAssertGreaterThan(Date().timeIntervalSince(t1), 0.2, "second chunk waits for refill")
    }

    // MARK: Backup bookkeeping

    func testExcludesDefaults() {
        let ex = BackupSyncExcludes.default
        XCTAssertTrue(ex.shouldSkipDirectory(named: "node_modules"))
        XCTAssertFalse(ex.shouldSkipDirectory(named: "Photos"))
        XCTAssertTrue(ex.shouldSkipFile(named: ".DS_Store"))
        XCTAssertTrue(ex.shouldSkipFile(named: "mod.PYC"))
        XCTAssertFalse(ex.shouldSkipFile(named: "pyc"), "a bare name is not an extension")
        XCTAssertTrue(ex.shouldSkipRelativePath("app/node_modules/x/index.js"))
        XCTAssertTrue(ex.shouldSkipRelativePath("a/Thumbs.db"))
        XCTAssertFalse(ex.shouldSkipRelativePath("a/b/c.jpg"))
        let custom = try? JSONDecoder().decode(BackupSyncExcludes.self, from: JSONEncoder().encode(ex))
        XCTAssertEqual(custom, ex)
    }

    func testSyncFingerprint() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fp = BackupFileFingerprint(size: 10, contentModification: date)
        XCTAssertTrue(fp.matches(size: 10, contentModification: date))
        XCTAssertFalse(fp.matches(size: 11, contentModification: date))
        XCTAssertFalse(fp.matches(size: 10, contentModification: date.addingTimeInterval(5)))
        XCTAssertEqual(BackupSyncState.key(vaultFolder: "Photos", relativePath: "a/b.jpg"), "Photos/a/b.jpg")
    }

    // MARK: VaultSettings

    func testSettingsLegacyDecodingAndHelpers() throws {
        let legacyLocal = try JSONDecoder().decode(VaultSettings.self, from: Data(#"{"localVaultPath":"/v"}"#.utf8))
        XCTAssertEqual(legacyLocal.storageMode, .local, "old configs with a local path were local vaults")
        XCTAssertTrue(legacyLocal.isComplete)
        let legacyS3 = try JSONDecoder().decode(VaultSettings.self, from: Data(#"{"endpoint":"https://e","bucket":"b","accessKey":"a","prefix":"x"}"#.utf8))
        XCTAssertEqual(legacyS3.storageMode, .s3)
        XCTAssertEqual(legacyS3.region, "us-east-1")
        XCTAssertTrue(legacyS3.isComplete)
        XCTAssertEqual(legacyS3.vaultObjectKeyPreview, "b/x/vault.cryptomator")
        XCTAssertEqual(VaultSettings().vaultObjectKeyPreview, "<bucket>/vault.cryptomator")
        XCTAssertFalse(VaultSettings(endpoint: "https://e", bucket: "", accessKey: "a").isComplete)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyS3)) as? [String: Any]
        XCTAssertEqual(encoded?["prefix"] as? String, "x/", "prefix is stored with its trailing slash")
        XCTAssertNil(encoded?["localVaultPath"], "empty local path is not written")
        XCTAssertEqual(VaultSettings(prefix: "  ").normalizedPrefix, "")
    }

    // MARK: Errors and explainer

    func testEveryVaultErrorHasAMessage() {
        let all: [VaultError] = [
            .unlockFailed, .unsupportedFormat(7), .unsupportedCipherCombo("X"), .missingVaultConfig, .missingMasterkey,
            .unsupportedScryptParameters(costParam: 1 << 30, blockSize: 8), .invalidJWT, .pathNotFound("/p"),
            .notAFile("f"), .notADirectory("d"), .invalidPath("x"), .alreadyExists("a"), .directoryNotEmpty("d"),
            .store(.notFound("k")),
        ]
        for e in all {
            let text = e.errorDescription ?? ""
            XCTAssertFalse(text.isEmpty, "\(e)")
        }
    }

    func testExplainerRemainingBranches() {
        XCTAssertNil(S3ErrorExplainer.detail(fromTransportMessage: "NSURLErrorDomain -1009: offline"))
        let raw = S3ErrorExplainer.detail(fromTransportMessage: "HTTP 400 for k (PUT) <Error><Code>InvalidBucketName</Code><Message>bad</Message></Error>")
        XCTAssertEqual(raw?.code, "InvalidBucketName")
        XCTAssertEqual(raw?.method, "PUT")
        XCTAssertEqual(raw?.key, "k")
        XCTAssertTrue(S3ErrorExplainer.explain(raw!, bucket: "Bad_Name").contains("isn't a valid bucket name"))
        let cut = S3ErrorBody.parse(embeddedIn: "HTTP 500 for k (GET) <Error><Code>InternalError</Code><Mess")
        XCTAssertEqual(cut?.code, "InternalError", "a body cut short keeps the fields that survived")
        let generic = S3ErrorExplainer.explain(S3FailureDetail(status: 500, method: "GET", key: "k", code: "InternalError", message: "oops."), bucket: nil)
        XCTAssertEqual(generic, "The S3 server returned HTTP 500 for GET k: InternalError: oops.")
        XCTAssertEqual(S3ErrorBody(code: "C").summary, "C")
        XCTAssertEqual(S3ErrorBody(message: "M").summary, "M")
        XCTAssertEqual(S3ErrorBody().summary, "")
        XCTAssertTrue(S3FailureDetail(method: "DELETE").isWrite)
        XCTAssertFalse(S3FailureDetail(method: "HEAD").isWrite)
        XCTAssertEqual(S3ErrorExplainer.humanReadable(ObjectStoreError.notFound("k"), bucket: nil), "object not found: k")
    }

    // MARK: Names and key backup

    func testKeyBackupFolderNameIsSafeAndDated() {
        let date = Date(timeIntervalSince1970: 0)
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(VaultKeyBackup.folderName(vaultName: "Work", date: date, timeZone: utc), "CryptoMako-Work-key-backup-1970-01-01")
        XCTAssertEqual(VaultKeyBackup.folderName(vaultName: "..a/b:c\u{7}", date: date, timeZone: utc), "CryptoMako-a-b-c--key-backup-1970-01-01")
        XCTAssertEqual(VaultKeyBackup.folderName(vaultName: "   ", date: date, timeZone: utc), "CryptoMako-Vault-key-backup-1970-01-01")
    }

    func testDisplayNameEdgeCases() {
        XCTAssertEqual(VaultDisplayName.problem("...", others: []), .empty)
        XCTAssertEqual(VaultDisplayName.problem("a\u{1}b", others: []), .disallowedCharacter("\u{1}"))
        XCTAssertTrue(VaultDisplayName.Problem.disallowedCharacter("\u{1}").description.contains("control character"))
        XCTAssertNil(VaultDisplayName.problem("Café", others: ["Cafe"]), "accents differ")
        let long = String(repeating: "v", count: 40)
        XCTAssertEqual(VaultDisplayName.uniquified(long, others: [long]).count, 40)
        let local = VaultSettings(storageMode: .local, localVaultPath: "/tmp/.hidden vault")
        XCTAssertEqual(VaultDisplayName.suggested(for: local, others: []), "hidden vault")
    }

    func testProfilesStoreSaveFailsLoudly() {
        let store = VaultProfilesStore()
        XCTAssertThrowsError(try store.save(to: nil))
        XCTAssertThrowsError(try store.save(to: URL(fileURLWithPath: "/dev/null/nope/vaults.json")))
    }

    func testDestinationsFallBackToFirstVaultWhenNoLegacy() {
        let a = VaultProfile(id: "A", name: "A", settings: VaultSettings())
        let store = VaultProfilesStore(profiles: [a])
        XCTAssertEqual(BackupDestinations.resolve(BackupSource(path: "/x"), store: store), .vault("A"))
        XCTAssertEqual(a.locationSummary, "<bucket>/ · ")
        XCTAssertEqual(VaultProfile(name: "L", settings: VaultSettings(storageMode: .local, localVaultPath: "/v")).locationSummary, "/v")
    }

    // MARK: DirectoryIndex over a real (in-memory) vault

    func testDirectoryIndexResolvesChildrenAndParents() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await VaultCreator.create(store: store, location: .local(), passphrase: "longenough")
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "A")
        let b = try await session.createDirectory(parentDirId: a.dirId!, cleartextName: "B")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("di-\(UUID().uuidString)")
        try Data("x".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = try await session.createOrOverwriteFile(parentDirId: b.dirId!, cleartextName: "f.txt", contentsURL: tmp)

        let index = DirectoryIndex(session: session)
        let rootKids = try await index.children(of: "").map(\.cleartextName)
        XCTAssertEqual(rootKids, ["A"])
        let infoB = try await index.directoryInfo(dirId: b.dirId!, hintParent: a.dirId!)
        XCTAssertEqual(infoB, DirectoryIndex.DirInfo(parentDirId: a.dirId!, name: "B"))
        let found = try await index.file(parentDirId: b.dirId!, cipherName: file.cipherName)
        XCTAssertEqual(found?.cleartextName, "f.txt")
        let missing = try await index.file(parentDirId: b.dirId!, cipherName: "nope.c9r")
        XCTAssertNil(missing)
    }
}
