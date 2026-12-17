import XCTest
import Foundation
@testable import CryptoMakoVault
@testable import CryptoMakoS3
@testable import CryptoMakoShared

/// Security regressions (NVD / CVE-2026-32310, JWT algorithms, name validation)
/// and coverage tests for shared / vault helpers.
final class ProductionReadinessTests: XCTestCase {

    // MARK: - CVE-2026-32310 & Hub-scheme regression

    /// A tampered vault.cryptomator with path-traversal or Hub kid values must never
    /// cause VaultSession.unlock to request any key other than `<prefix>masterkey.cryptomator`.
    func testUnlockIgnoresMaliciousKidAndNeverTraversesPath() async throws {
        final class RecordingStore: ObjectStore, @unchecked Sendable {
            let inner: InMemoryStore
            private let lock = NSLock()
            private(set) var requestedKeys: [String] = []
            init(_ inner: InMemoryStore) { self.inner = inner }
            private func record(_ k: String) { lock.lock(); requestedKeys.append(k); lock.unlock() }
            func getObject(key: String) async throws -> Data {
                record(key)
                return try await inner.getObject(key: key)
            }
            func getObject(key: String, to fileURL: URL) async throws {
                record(key)
                try await inner.getObject(key: key, to: fileURL)
            }
            func headObject(key: String) async throws -> ListedObject {
                record(key)
                return try await inner.headObject(key: key)
            }
            func listImmediate(prefix: String) async throws -> PrefixListing {
                try await inner.listImmediate(prefix: prefix)
            }
            func putObject(key: String, data: Data) async throws {
                try await inner.putObject(key: key, data: data)
            }
            func deleteObject(key: String) async throws {
                try await inner.deleteObject(key: key)
            }
        }

        let maliciousKids = [
            "masterkeyfile:../../etc/passwd",
            "masterkeyfile:///etc/passwd",
            "masterkeyfile://attacker/share/masterkey.cryptomator",
            "hub+http://evil.example/api/vaults/1",
            "hub+https://evil.example/api/vaults/1",
        ]

        let loc = VaultLocation.local(prefix: "v1")
        let base = InMemoryStore(objects: [:])
        _ = try await VaultCreator.create(store: base, location: loc, passphrase: "correct-horse-battery")
        let masterkeyData = try await base.getObject(key: loc.key("masterkey.cryptomator"))

        for badKid in maliciousKids {
            let store = InMemoryStore(objects: [:])
            try await store.putObject(key: loc.key("masterkey.cryptomator"), data: masterkeyData)
            // Unsigned / wrongly-signed JWT with malicious kid
            let forged = try VaultJWT.sign(
                header: ["alg": "HS256", "typ": "JWT", "kid": badKid],
                payload: ["format": 8, "cipherCombo": "SIV_GCM", "jti": "forged"],
                rawKey: Array(repeating: 0xAA, count: 64)
            )
            try await store.putObject(key: loc.key("vault.cryptomator"), data: Data(forged.utf8))
            let rec = RecordingStore(store)

            do {
                _ = try await VaultSession.unlock(location: loc, passphrase: "correct-horse-battery", store: rec)
                XCTFail("Expected unlock to fail for tampered JWT with kid=\(badKid)")
            } catch VaultError.unlockFailed {
                // Expected: signature fails closed.
            }
            XCTAssertEqual(
                rec.requestedKeys,
                [loc.key("vault.cryptomator"), loc.key("masterkey.cryptomator")],
                "Unlock must only read vault.cryptomator and masterkey.cryptomator for kid=\(badKid)"
            )
        }
    }

    // MARK: - VaultJWT algorithms and error handling

    func testVaultJWTHS256HS384HS512AndInvalidCases() throws {
        let key: [UInt8] = Array(0..<64)
        let payloadObj: [String: Any] = ["format": 8, "cipherCombo": "SIV_GCM", "shorteningThreshold": 220, "jti": "id-1"]

        for alg in ["HS256", "HS384", "HS512"] {
            let token = try VaultJWT.sign(header: ["alg": alg, "typ": "JWT"], payload: payloadObj, rawKey: key)
            let verified = try VaultJWT.verify(token: token, rawKey: key)
            XCTAssertEqual(verified.format, 8)
            XCTAssertEqual(verified.cipherCombo, "SIV_GCM")
            XCTAssertEqual(verified.jti, "id-1")

            // Tampered signature must fail
            let parts = token.split(separator: ".").map(String.init)
            let tampered = parts[0] + "." + parts[1] + "." + VaultJWT.base64URLEncode(Data(repeating: 0, count: 32))
            XCTAssertThrowsError(try VaultJWT.verify(token: tampered, rawKey: key))
        }

        // Unsupported sign algorithm
        XCTAssertThrowsError(try VaultJWT.sign(header: ["alg": "RS256"], payload: payloadObj, rawKey: key))
        XCTAssertThrowsError(try VaultJWT.sign(header: ["alg": "none"], payload: payloadObj, rawKey: key))

        // Unsupported verify algorithm
        let badHeader = VaultJWT.base64URLEncode(Data("{\"alg\":\"none\"}".utf8))
        let body = VaultJWT.base64URLEncode(Data("{\"format\":8,\"cipherCombo\":\"SIV_GCM\"}".utf8))
        XCTAssertThrowsError(try VaultJWT.verify(token: "\(badHeader).\(body).AAAA", rawKey: key))

        // Malformed part count & invalid base64url
        XCTAssertThrowsError(try VaultJWT.decodeUnverified("only.two"))
        XCTAssertThrowsError(try VaultJWT.verify(token: "only.two", rawKey: key))
        XCTAssertThrowsError(try VaultJWT.base64URLDecode("!!!invalid!!!"))
    }

    // MARK: - VaultNameValidator

    func testVaultNameValidatorRejectsUnsafeNames() throws {
        XCTAssertTrue(VaultNameValidator.isValid("report 2026.pdf"))
        XCTAssertTrue(VaultNameValidator.isValid("日本語.txt"))
        XCTAssertTrue(VaultNameValidator.isValid("...dots"))
        XCTAssertNoThrow(try VaultNameValidator.validate("ok.txt"))

        let invalid = [
            "",
            ".",
            "..",
            "a/b",
            "/leading",
            "nul\u{0000}byte",
            "ctrl\u{0007}bell",
            "tab\tname",
            "newline\nname",
            "del\u{007F}char",
            "c1\u{0085}nel",
            "c1\u{009F}end",
        ]
        for bad in invalid {
            XCTAssertFalse(VaultNameValidator.isValid(bad), "Expected invalid: \(bad.debugDescription)")
            XCTAssertThrowsError(try VaultNameValidator.validate(bad)) { err in
                guard case VaultError.invalidPath = err else {
                    XCTFail("Expected invalidPath for \(bad.debugDescription), got \(err)")
                    return
                }
            }
        }
    }

    // MARK: - Models

    func testModelsHelpers() {
        let local = VaultLocation.local(prefix: "sub")
        XCTAssertEqual(local.prefix, "sub/")
        XCTAssertEqual(local.key("vault.cryptomator"), "sub/vault.cryptomator")
        XCTAssertEqual(VaultLocation.normalizePrefix(""), "")
        XCTAssertEqual(VaultLocation.normalizePrefix("a/"), "a/")

        let cfg = VaultConfig(format: 8, shorteningThreshold: 220, cipherCombo: "SIV_GCM", jti: "j", kid: "k")
        XCTAssertEqual(cfg.schemeName, "SIV_GCM")

        let dirNode = VaultNode(cleartextName: "docs", kind: .directory, cipherName: "abc.c9r", parentDirId: "", dirId: "uuid-1", ciphertextKey: "k")
        XCTAssertEqual(dirNode.itemId, "d:uuid-1")
        let fileNode = VaultNode(cleartextName: "a.txt", kind: .file, cipherName: "xyz.c9r", parentDirId: "uuid-1", dirId: nil, ciphertextKey: "k")
        XCTAssertEqual(fileNode.itemId, "f:uuid-1/xyz.c9r")
        let symNode = VaultNode(cleartextName: "link", kind: .symlink, cipherName: "lnk.c9r", parentDirId: "", dirId: nil, ciphertextKey: "k")
        XCTAssertEqual(symNode.itemId, "f:/lnk.c9r")
    }

    // MARK: - VaultCreator error paths & probe

    func testVaultCreatorErrorsAndProbe() async throws {
        XCTAssertNotNil(VaultCreator.passwordProblem("short", confirm: "short"))
        XCTAssertNotNil(VaultCreator.passwordProblem("longenough", confirm: "different"))
        XCTAssertNil(VaultCreator.passwordProblem("longenough", confirm: "longenough"))

        XCTAssertTrue(VaultCreator.CreateError.notEmpty(["vault.cryptomator"]).localizedDescription.contains("vault.cryptomator"))
        XCTAssertTrue(VaultCreator.CreateError.weakPassword("too short").localizedDescription.contains("too short"))
        XCTAssertTrue(VaultCreator.CreateError.verifyFailed("boom").localizedDescription.contains("boom"))
        XCTAssertTrue(VaultCreator.CreateError.notWritable("denied").localizedDescription.contains("denied"))
        XCTAssertTrue(VaultCreator.CreateError.notDeletable(reason: "no del", leftover: "k").localizedDescription.contains("k"))

        let store = InMemoryStore(objects: [:])
        let loc = VaultLocation.local(prefix: "p")
        let emptyProbe = try await VaultCreator.probe(store: store, location: loc)
        XCTAssertEqual(emptyProbe, VaultCreator.Probe.empty)

        try await store.putObject(key: loc.key("masterkey.cryptomator"), data: Data("{}".utf8))
        let partialProbe = try await VaultCreator.probe(store: store, location: loc)
        XCTAssertEqual(partialProbe, VaultCreator.Probe.partialVault(["masterkey.cryptomator"]))

        try await store.putObject(key: loc.key("vault.cryptomator"), data: Data("jwt".utf8))
        let existingProbe = try await VaultCreator.probe(store: store, location: loc)
        XCTAssertEqual(existingProbe, VaultCreator.Probe.existingVault)

        // Write check failures (notWritable & notDeletable)
        final class FailingStore: ObjectStore, @unchecked Sendable {
            let failPut: Bool
            let failDelete: Bool
            init(failPut: Bool, failDelete: Bool) { self.failPut = failPut; self.failDelete = failDelete }
            func getObject(key: String) async throws -> Data { throw ObjectStoreError.notFound(key) }
            func getObject(key: String, to fileURL: URL) async throws { throw ObjectStoreError.notFound(key) }
            func headObject(key: String) async throws -> ListedObject { throw ObjectStoreError.notFound(key) }
            func listImmediate(prefix: String) async throws -> PrefixListing { PrefixListing(objects: [], commonPrefixes: []) }
            func putObject(key: String, data: Data) async throws {
                if failPut { throw ObjectStoreError.accessDenied(key) }
            }
            func deleteObject(key: String) async throws {
                if failDelete { throw ObjectStoreError.accessDenied(key) }
            }
        }

        do {
            try await VaultCreator.checkWriteAccess(store: FailingStore(failPut: true, failDelete: false), location: loc)
            XCTFail("Expected notWritable")
        } catch VaultCreator.CreateError.notWritable {}

        do {
            try await VaultCreator.checkWriteAccess(store: FailingStore(failPut: false, failDelete: true), location: loc)
            XCTFail("Expected notDeletable")
        } catch VaultCreator.CreateError.notDeletable {}
    }

    // MARK: - VaultKeyBackup

    func testVaultKeyBackupFolderNameAndPermissions() async throws {
        let fixed = Date(timeIntervalSince1970: 1_765_929_600) // 2025-12-17 UTC
        let utc = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(
            VaultKeyBackup.folderName(vaultName: "  ..my/vault:name\\here\u{0001} ", date: fixed, timeZone: utc),
            "CryptoMako-my-vault-name-here--key-backup-2025-12-17"
        )
        XCTAssertEqual(
            VaultKeyBackup.folderName(vaultName: "...", date: fixed, timeZone: utc),
            "CryptoMako-Vault-key-backup-2025-12-17"
        )
        XCTAssertTrue(VaultKeyBackup.BackupError.missing("a").localizedDescription.contains("a"))
        XCTAssertTrue(VaultKeyBackup.BackupError.empty("b").localizedDescription.contains("b"))
        XCTAssertTrue(VaultKeyBackup.BackupError.verifyFailed("c").localizedDescription.contains("c"))

        let store = InMemoryStore(objects: [:])
        let loc = VaultLocation.local()
        try await store.putObject(key: "masterkey.cryptomator", data: Data("mk".utf8))
        try await store.putObject(key: "vault.cryptomator", data: Data("vt".utf8))

        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("cm-kb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }

        let first = try await VaultKeyBackup.write(store: store, location: loc, vaultName: "Docs", into: parent, now: fixed)
        let second = try await VaultKeyBackup.write(store: store, location: loc, vaultName: "Docs", into: parent, now: fixed)
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent)
        XCTAssertTrue(second.lastPathComponent.hasSuffix(" 2"))

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: first.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: first.appendingPathComponent("masterkey.cryptomator").path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    // MARK: - PasswordStrength

    func testPasswordStrengthTiersAndLabels() {
        XCTAssertEqual(PasswordStrength.evaluate(""), .tooShort)
        XCTAssertEqual(PasswordStrength.evaluate("1234567"), .tooShort)
        XCTAssertEqual(PasswordStrength.evaluate("aaaaaaaaaa"), .weak) // <= 3 unique chars
        XCTAssertEqual(PasswordStrength.evaluate("abcdefgh"), .weak)   // 8 chars, 1 class
        XCTAssertEqual(PasswordStrength.evaluate("abcdefghijkl"), .fair) // 12 chars, 1 class
        XCTAssertEqual(PasswordStrength.evaluate("Abcdef1234"), .fair)   // 10 chars, 3 classes
        XCTAssertEqual(PasswordStrength.evaluate("Abcdef12345678"), .strong) // 14 chars, 3 classes
        XCTAssertEqual(PasswordStrength.evaluate("correct horse battery staple"), .strong) // >= 20 chars

        XCTAssertTrue(PasswordStrength.tooShort < PasswordStrength.weak)
        XCTAssertTrue(PasswordStrength.weak < PasswordStrength.fair)
        XCTAssertTrue(PasswordStrength.fair < PasswordStrength.strong)

        for tier in [PasswordStrength.tooShort, .weak, .fair, .strong] {
            XCTAssertFalse(tier.label.isEmpty)
        }
    }

    // MARK: - BackupSyncState

    func testBackupSyncStateFingerprintAndCoding() throws {
        let t = Date(timeIntervalSince1970: 1_700_000_000.5)
        let fp = BackupFileFingerprint(size: 4096, contentModification: t)
        XCTAssertTrue(fp.matches(size: 4096, contentModification: t))
        XCTAssertTrue(fp.matches(size: 4096, contentModification: t.addingTimeInterval(0.0005)))
        XCTAssertFalse(fp.matches(size: 4095, contentModification: t))
        XCTAssertFalse(fp.matches(size: 4096, contentModification: t.addingTimeInterval(0.01)))

        let k = BackupSyncState.key(vaultFolder: "Photos", relativePath: "2026/a.jpg")
        XCTAssertEqual(k, "Photos/2026/a.jpg")

        let state = BackupSyncState(files: [k: fp])
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(BackupSyncState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(BackupSyncState.empty.files, [:])
    }

    // MARK: - BackupSyncExcludes

    func testBackupSyncExcludesDefaultsAndCustom() throws {
        let ex = BackupSyncExcludes.default
        XCTAssertTrue(ex.shouldSkipDirectory(named: "node_modules"))
        XCTAssertTrue(ex.shouldSkipDirectory(named: ".git"))
        XCTAssertFalse(ex.shouldSkipDirectory(named: "Documents"))

        XCTAssertTrue(ex.shouldSkipFile(named: ".DS_Store"))
        XCTAssertTrue(ex.shouldSkipFile(named: "Thumbs.db"))
        XCTAssertTrue(ex.shouldSkipFile(named: "module.PYC"))
        XCTAssertTrue(ex.shouldSkipFile(named: "cache.pyo"))
        XCTAssertFalse(ex.shouldSkipFile(named: "pyc")) // no dot
        XCTAssertFalse(ex.shouldSkipFile(named: "report.pdf"))

        XCTAssertTrue(ex.shouldSkipRelativePath("app/node_modules/pkg/index.js"))
        XCTAssertTrue(ex.shouldSkipRelativePath("src/a/.DS_Store"))
        XCTAssertTrue(ex.shouldSkipRelativePath("src/foo.pyc"))
        XCTAssertFalse(ex.shouldSkipRelativePath("src/app/main.swift"))

        let custom = BackupSyncExcludesStore(excludes: BackupSyncExcludes(directoryNames: ["tmp"], fileNames: ["a.tmp"], fileExtensions: ["log"]))
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(BackupSyncExcludesStore.self, from: encoded)
        XCTAssertEqual(decoded, custom)
        XCTAssertTrue(decoded.excludes.shouldSkipRelativePath("dir/app.LOG"))
    }

    // MARK: - BackupSources

    func testBackupSourcesStoreLifecycleAndLegacyDecode() throws {
        // Legacy displayName-only JSON and empty-name fallback
        let legacyJSON = Data("{\"id\":\"s1\",\"path\":\"/tmp/Photos\",\"displayName\":\"MyPhotos\"}".utf8)
        var src = try JSONDecoder().decode(BackupSource.self, from: legacyJSON)
        XCTAssertEqual(src.vaultFolderName, "MyPhotos")
        XCTAssertEqual(src.displayName, "MyPhotos")
        src.displayName = ""
        XCTAssertEqual(src.vaultFolderName, "Backup")

        let noNameJSON = Data("{\"id\":\"s2\",\"path\":\"/\"}".utf8)
        let fallbackSrc = try JSONDecoder().decode(BackupSource.self, from: noNameJSON)
        XCTAssertEqual(fallbackSrc.vaultFolderName, "/")

        let encoded = try JSONEncoder().encode(src)
        let roundTripped = try JSONDecoder().decode(BackupSource.self, from: encoded)
        XCTAssertEqual(roundTripped.id, "s1")

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cm-bs-\(UUID().uuidString)", isDirectory: true)
        let sub = tmp.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var store = BackupSourcesStore.empty
        let first = store.addSource(path: tmp.path, displayName: "Root", destinationVaultID: nil)
        XCTAssertFalse(first.alreadyListed)
        XCTAssertNil(first.softWarn)

        // Duplicate (same folder, same vault)
        let dup = store.addSource(path: tmp.path, destinationVaultID: nil)
        XCTAssertTrue(dup.alreadyListed)

        // Same folder into a different vault is allowed
        let otherVault = store.addSource(path: tmp.path, destinationVaultID: "v2")
        XCTAssertFalse(otherVault.alreadyListed)

        // Nested folder produces softWarn
        let nested = store.addSource(path: sub.path, destinationVaultID: "v2")
        XCTAssertFalse(nested.alreadyListed)
        XCTAssertNotNil(nested.softWarn)

        // Assign missing destinations
        XCTAssertTrue(store.assignMissingDestinations(to: "v1"))
        XCTAssertFalse(store.assignMissingDestinations(to: "v1"))

        // markFullSync & source(matchingPath:)
        let syncDate = Date(timeIntervalSince1970: 1_765_000_000)
        XCTAssertTrue(store.markFullSync(id: first.source.id, at: syncDate))
        XCTAssertFalse(store.markFullSync(id: "unknown"))
        XCTAssertEqual(store.source(matchingPath: tmp.path, destinationVaultID: "v1")?.lastFullSyncAt, syncDate)

        store.removeSource(id: nested.source.id)
        XCTAssertNil(store.source(matchingPath: sub.path, destinationVaultID: "v2"))
    }

    // MARK: - TransferMetrics & TransferSnapshot

    func testTransferSnapshotFormattingAndMetricsFlow() async {
        XCTAssertEqual(TransferSnapshot.formatBytes(0), "0 B")
        XCTAssertEqual(TransferSnapshot.formatBytes(999), "999 B")
        XCTAssertEqual(TransferSnapshot.formatBytes(1_500), "1.5 KB")
        XCTAssertEqual(TransferSnapshot.formatBytes(2_500_000), "2.5 MB")
        XCTAssertEqual(TransferSnapshot.formatBytes(3_250_000_000), "3.25 GB")

        XCTAssertEqual(TransferSnapshot.formatRate(-5), "0 B/s")
        XCTAssertEqual(TransferSnapshot.formatRate(0.5), "0 B/s")
        XCTAssertEqual(TransferSnapshot.formatRate(512), "512 B/s")
        XCTAssertEqual(TransferSnapshot.formatRate(2_000), "2.0 KB/s")
        XCTAssertEqual(TransferSnapshot.formatRate(5_000_000), "5.0 MB/s")
        XCTAssertEqual(TransferSnapshot.formatRate(2_000_000_000), "2.00 GB/s")

        let now = Date()
        let active = TransferSnapshot(
            inFlight: 2,
            completedPuts: 5,
            failedPuts: 1,
            completedDeletes: 3,
            bytesUploaded: 10_000,
            bytesDownloaded: 20_000,
            currentName: "doc.pdf",
            lastError: "timeout",
            lastRemoteCommitAt: now.addingTimeInterval(-10),
            uploadBytesPerSecond: 4096,
            updatedAt: now
        )
        XCTAssertEqual(active.liveUploadBytesPerSecond(now: now), 4096)
        let tip = active.tooltip
        XCTAssertTrue(tip.contains("Uploading: doc.pdf (2 in flight)"))
        XCTAssertTrue(tip.contains("Deleted: 3 remote objects"))
        XCTAssertTrue(tip.contains("Failed puts: 1"))
        XCTAssertTrue(tip.contains("Bandwidth:"))
        XCTAssertTrue(tip.contains("Last error: timeout"))

        var idle = active
        idle.inFlight = 0
        idle.currentName = nil
        XCTAssertEqual(idle.liveUploadBytesPerSecond(now: now), 0) // lastRemoteCommitAt was 10s ago
        idle.lastRemoteCommitAt = now.addingTimeInterval(-1)
        XCTAssertEqual(idle.liveUploadBytesPerSecond(now: now), 4096)
        XCTAssertTrue(idle.tooltip.contains("Idle"))

        TransferMetrics.reset()
        TransferMetrics.beginPut(name: "a.bin")
        TransferMetrics.endPutSuccess(bytes: 2048)
        TransferMetrics.beginPut(name: "b.bin")
        TransferMetrics.endPutFailure("network lost")
        TransferMetrics.recordDeleteSuccess()
        TransferMetrics.recordDownload(bytes: 1024)
        let snap = TransferMetrics.load()
        XCTAssertEqual(snap.inFlight, 0)
        XCTAssertEqual(snap.completedPuts, 1)
        XCTAssertEqual(snap.failedPuts, 1)
        XCTAssertEqual(snap.completedDeletes, 1)
        XCTAssertEqual(snap.bytesUploaded, 2048)
        XCTAssertEqual(snap.bytesDownloaded, 1024)
        XCTAssertEqual(snap.lastError, "network lost")

        let drained = await TransferMetrics.waitUntilIdle(timeoutSeconds: 1, quietSeconds: 0.05)
        XCTAssertTrue(drained)
        TransferMetrics.reset()
    }

    // MARK: - ConnectionConfigLoader

    func testConnectionConfigLoaderPathsAndErrors() throws {
        XCTAssertEqual(ConnectionConfigError.missing("x").localizedDescription, "missing x")
        XCTAssertEqual(ConnectionConfigError.invalid("bad").localizedDescription, "bad")

        // Missing password env
        XCTAssertThrowsError(try ConnectionConfigLoader.resolve(ConnectionRequest(), environment: [:]))

        // Local path
        let localCfg = try ConnectionConfigLoader.resolve(
            ConnectionRequest(localPath: "/tmp/vault"),
            environment: ["CRYPTOMAKO_PASSWORD": "pw"]
        )
        XCTAssertTrue(localCfg.isLocal)
        XCTAssertEqual(localCfg.localRoot?.path, "/tmp/vault")

        // CLI JSON config file fallback
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("poc-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let poc = PocConfig(endpoint: "https://s3.example.com", region: "eu-west-1", bucket: "bkt", prefix: "p/", accessKey: "AK")
        try JSONEncoder().encode(poc).write(to: tmpFile)

        let resolved = try ConnectionConfigLoader.resolve(
            ConnectionRequest(configURL: tmpFile, virtualHosted: true),
            environment: ["CRYPTOMAKO_PASSWORD": "pw", "CRYPTOMAKO_SECRET_KEY": "sk"]
        )
        XCTAssertFalse(resolved.isLocal)
        XCTAssertEqual(resolved.endpoint.absoluteString, "https://s3.example.com")
        XCTAssertEqual(resolved.region, "eu-west-1")
        XCTAssertEqual(resolved.bucket, "bkt")
        XCTAssertEqual(resolved.prefix, "p/")
        XCTAssertEqual(resolved.accessKey, "AK")
        XCTAssertEqual(resolved.secretKey, "sk")
        XCTAssertFalse(resolved.pathStyle)

        // Missing secret key
        XCTAssertThrowsError(try ConnectionConfigLoader.resolve(
            ConnectionRequest(configURL: tmpFile),
            environment: ["CRYPTOMAKO_PASSWORD": "pw"]
        ))

        // Missing endpoint / bucket / accessKey
        let emptyFile = FileManager.default.temporaryDirectory.appendingPathComponent("poc-empty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: emptyFile) }
        let env = ["CRYPTOMAKO_PASSWORD": "pw", "CRYPTOMAKO_SECRET_KEY": "sk"]
        XCTAssertThrowsError(try ConnectionConfigLoader.resolve(ConnectionRequest(configURL: emptyFile), environment: env))
        XCTAssertThrowsError(try ConnectionConfigLoader.resolve(ConnectionRequest(configURL: emptyFile, endpoint: "https://s3.example.com"), environment: env))
        XCTAssertThrowsError(try ConnectionConfigLoader.resolve(ConnectionRequest(configURL: emptyFile, endpoint: "https://s3.example.com", bucket: "b"), environment: env))
    }
}
