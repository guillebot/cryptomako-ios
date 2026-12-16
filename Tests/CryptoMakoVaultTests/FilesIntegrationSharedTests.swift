import CryptoMakoS3
@testable import CryptoMakoShared
@testable import CryptoMakoVault
import Foundation
import XCTest

/// App-side pieces of the Files integration that live in CryptoMakoShared: the add /
/// re-import guard, which Files locations get removed, the "CryptoMako - <vault>" names,
/// and the share-sheet inbox.
final class VaultAdmissionTests: XCTestCase {
    private func s3(_ endpoint: String = "https://s3.example.com", bucket: String = "photos", prefix: String = "vault") -> VaultSettings {
        VaultSettings(endpoint: endpoint, bucket: bucket, prefix: prefix, accessKey: "AK")
    }

    func testFilesDomainIdentifier() {
        XCTAssertNil(VaultProfilesStore.filesDomainIdentifier(jti: nil, isLocal: false))
        XCTAssertNil(VaultProfilesStore.filesDomainIdentifier(jti: "", isLocal: false))
        XCTAssertNil(VaultProfilesStore.filesDomainIdentifier(jti: "J1", isLocal: true), "local vaults get no Files location")
        XCTAssertEqual(VaultProfilesStore.filesDomainIdentifier(jti: "J1", isLocal: false), AppIdentifiers.domainIdentifier(jti: "J1"))
        XCTAssertTrue(AppIdentifiers.domainIdentifier(jti: "J1").hasPrefix(VaultProfilesStore.domainPrefix))
    }

    func testReimportOfALockedVaultIsRefusedAndNothingChanges() throws {
        let domain = AppIdentifiers.domainIdentifier(jti: "J-kapps1")
        var kapps = VaultProfile(name: "kapps1", settings: s3(), domainIdentifier: domain)
        kapps.leaveNoTracesWhenLocked = true // locked vaults of this kind have no Files location right now
        let other = VaultProfile(name: "Other", settings: s3(bucket: "other"), domainIdentifier: AppIdentifiers.domainIdentifier(jti: "J-other"))
        let store = VaultProfilesStore(profiles: [kapps, other])
        let suite = "cm-adm-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(AppUnlockMarker.isUnlockedInApp(vaultID: kapps.id, store: defaults), "kapps1 is locked")

        // The same vault shared from the Mac as a QR code, scanned on this iPhone.
        let payload = VaultSharePayload(name: "kapps1", settings: kapps.settings, secretKey: "sk", password: "pw")
        let scanned = try VaultSharePayload.decode(payload.text)
        var imported = scanned.settings
        imported.normalizeForSave()
        let jtiAfterUnlock = "J-kapps1"
        let match = store.existingVault(domainIdentifier: VaultProfilesStore.filesDomainIdentifier(jti: jtiAfterUnlock, isLocal: false), settings: imported)
        XCTAssertEqual(match?.id, kapps.id, "refused whether the vault is locked or not")
        XCTAssertEqual(scanned.importName(others: store.profiles.map(\.name)), "kapps1 2", "the name alone would not have caught it")
        XCTAssertEqual(store, VaultProfilesStore(profiles: [kapps, other]), "the guard reads only")

        // Its Files location is never a removal candidate when another vault registers.
        let plan = FilesDomainPlan.toRemoveBeforeAdding(ownID: other.domainIdentifier!, registered: [domain, other.domainIdentifier!],
                                                        claimed: Set(store.profiles.compactMap(\.domainIdentifier)))
        XCTAssertEqual(plan, [other.domainIdentifier!])
    }

    func testSameLocationWithoutARecordedDomainIsADuplicate() {
        let legacy = VaultProfile(name: "Legacy", settings: s3("https://S3.Example.com/", prefix: "vault/"), domainIdentifier: nil)
        let store = VaultProfilesStore(profiles: [legacy])
        XCTAssertEqual(store.existingVault(domainIdentifier: nil, settings: s3("https://s3.example.com:443", prefix: "vault"))?.id, legacy.id)
        XCTAssertEqual(store.existingVault(domainIdentifier: "cryptomako.ios.new", settings: s3())?.id, legacy.id)
        XCTAssertNil(store.existingVault(domainIdentifier: nil, settings: s3(prefix: "other")))
        XCTAssertNil(store.existingVault(domainIdentifier: nil, settings: s3(bucket: "different")))
        XCTAssertNil(store.existingVault(domainIdentifier: nil, settings: s3("http://s3.example.com")), "different port is a different server")
        XCTAssertNil(store.existingVault(domainIdentifier: nil, settings: VaultSettings(storageMode: .local, localVaultPath: "/tmp/v")))
        // A vault whose domain is known is matched by domain, not location (a replaced vault
        // at the same place is a different vault).
        let known = VaultProfile(name: "Known", settings: s3(), domainIdentifier: "cryptomako.ios.A")
        XCTAssertNil(VaultProfilesStore(profiles: [known]).existingVault(domainIdentifier: "cryptomako.ios.B", settings: s3()))
        XCTAssertEqual(VaultProfilesStore(profiles: [known]).existingVault(domainIdentifier: "cryptomako.ios.A", settings: s3(bucket: "x"))?.id, known.id)
        XCTAssertEqual(VaultProfilesStore.remoteLocationKey(s3("not a url")), "not a url|photos|vault/")
    }

    func testDomainPlanWithSeveralVaults() {
        let a = "cryptomako.ios.A", b = "cryptomako.ios.B", orphan = "cryptomako.ios.gone"
        let registered = [a, b, orphan, "com.other.app.domain"]
        XCTAssertEqual(FilesDomainPlan.toRemoveBeforeAdding(ownID: a, registered: registered, claimed: [a, b]), [a, orphan])
        XCTAssertEqual(FilesDomainPlan.toRemoveBeforeAdding(ownID: b, registered: registered, claimed: [a, b]), [b, orphan])
        XCTAssertEqual(FilesDomainPlan.toRemoveBeforeAdding(ownID: "cryptomako.ios.C", registered: registered, claimed: [a, b, "cryptomako.ios.C"]), [orphan])
        XCTAssertEqual(FilesDomainPlan.toRemoveBeforeAdding(ownID: a, registered: [], claimed: [a]), [])
    }

    func testFilesLocationNames() {
        var p = VaultProfile(name: "Work", settings: s3(), domainIdentifier: "cryptomako.ios.W")
        XCTAssertEqual(p.filesName, "CryptoMako - Work")
        p.name = "Work 2027"
        XCTAssertEqual(p.filesName, "CryptoMako - Work 2027", "renames follow the vault name")
        XCTAssertEqual(p.domainIdentifier, "cryptomako.ios.W", "the domain id never changes, so the location is renamed in place")
        p.finderName = "  My Work  "
        XCTAssertEqual(p.filesName, "My Work")
        p.finderName = "   "
        XCTAssertEqual(p.filesName, "CryptoMako - Work 2027")
        let legacy = VaultProfile(name: VaultProfilesStore.legacyDisplayName, settings: s3(), usesLegacyStorage: true)
        XCTAssertEqual(legacy.filesName, "CryptoMako - Vault")
        XCTAssertEqual(VaultProfile.defaultFilesName(vaultName: "CryptoMako", legacy: false), "CryptoMako - CryptoMako")
        // Two vaults can't share a Files name.
        XCTAssertNotNil(FilesLocationName.problem("CryptoMako - Work 2027", others: ["CryptoMako - Work 2027"]))
        XCTAssertNil(FilesLocationName.problem("CryptoMako - Home", others: ["CryptoMako - Work 2027"]))
    }
}

final class ShareInboxTests: XCTestCase {
    private var root: URL!
    private var previous: URL?

    override func setUpWithError() throws {
        previous = ShareInbox.rootOverride
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cm-inbox-\(UUID().uuidString)")
        ShareInbox.rootOverride = root
    }

    override func tearDownWithError() throws {
        ShareInbox.rootOverride = previous
        try? FileManager.default.removeItem(at: root)
    }

    private func source(_ name: String, _ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cm-src-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return url
    }

    func testStagePerVaultAndUnassigned() throws {
        let a = try ShareInbox.stage(fileAt: source("photo.jpg", "jpg"), vaultID: "vault-A")
        let b = try ShareInbox.stage(fileAt: source("photo.jpg", "jpg again"), vaultID: "vault-A")
        let loose = try ShareInbox.stage(fileAt: source("doc.pdf", "pdf"))
        XCTAssertNotEqual(a, b, "the same name shared twice never overwrites")
        XCTAssertTrue(a.lastPathComponent.hasSuffix("-photo.jpg"))
        XCTAssertEqual(Set(ShareInbox.listStaged(vaultID: "vault-A").map(\.lastPathComponent)), [a.lastPathComponent, b.lastPathComponent])
        XCTAssertEqual(ShareInbox.listStaged(vaultID: "vault-A").count, 2)
        XCTAssertEqual(ShareInbox.listStaged().map(\.lastPathComponent), [loose.lastPathComponent], "per-vault folders aren't listed as files")
        XCTAssertEqual(ShareInbox.listStaged(vaultID: "vault-B"), [])
        XCTAssertTrue(BackupExclusion.isExcluded(root), "the cleartext inbox is kept out of backups")
        XCTAssertTrue(BackupExclusion.isExcluded(a))
        ShareInbox.remove(a)
        XCTAssertEqual(ShareInbox.listStaged(vaultID: "vault-A").count, 1)
        // VaultAppModel shows the original name.
        XCTAssertEqual(String(b.lastPathComponent.dropFirst(37)), "photo.jpg")
    }

    func testUnsafeVaultIdsFallBackToTheInboxRoot() throws {
        for bad in ["../escape", ".hidden", "a/b", ""] {
            XCTAssertEqual(try ShareInbox.directory(forVault: bad).standardizedFileURL, root.standardizedFileURL, bad)
        }
        XCTAssertEqual(try ShareInbox.directory(forVault: nil).standardizedFileURL, root.standardizedFileURL)
        let empty = try ShareInbox.stage(fileAt: source("x", "x"), preferredName: "")
        XCTAssertTrue(empty.lastPathComponent.contains("shared-"), empty.lastPathComponent)
        let renamed = try ShareInbox.stage(fileAt: source("x", "x"), preferredName: "Nice Name.txt", vaultID: "v")
        XCTAssertTrue(renamed.lastPathComponent.hasSuffix("-Nice Name.txt"))
    }

    func testPurgeStaleCoversPerVaultFolders() throws {
        let old = try ShareInbox.stage(fileAt: source("old.txt", "old"), vaultID: "v1")
        let fresh = try ShareInbox.stage(fileAt: source("new.txt", "new"), vaultID: "v1")
        let oldLoose = try ShareInbox.stage(fileAt: source("loose.txt", "l"))
        for url in [old, oldLoose] {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 24 * 3600)], ofItemAtPath: url.path)
        }
        XCTAssertEqual(ShareInbox.purgeStale(), 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldLoose.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertEqual(ShareInbox.purgeStale(maxAge: 0), 1)
    }

    func testNoInboxMeansNothingToDo() {
        ShareInbox.rootOverride = nil
        if ShareInbox.directoryURL == nil {
            XCTAssertEqual(ShareInbox.listStaged(), [])
            XCTAssertEqual(ShareInbox.purgeStale(), 0)
            XCTAssertThrowsError(try ShareInbox.ensureDirectory())
        }
        ShareInbox.rootOverride = root
    }
}

final class DirectoryIndexTests: XCTestCase {
    func testParentMapHintsWalksAndNodes() async throws {
        let store = InMemoryStore(objects: [:])
        let session = try await VaultCreator.create(store: store, location: .local(), passphrase: "directory-index-pass")
        let a = try await session.createDirectory(parentDirId: "", cleartextName: "a")
        let b = try await session.createDirectory(parentDirId: a.dirId!, cleartextName: "b")
        let c = try await session.createDirectory(parentDirId: b.dirId!, cleartextName: "c")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cm-di-\(UUID().uuidString)")
        try Data("f".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try await session.createOrOverwriteFile(parentDirId: b.dirId!, cleartextName: "f.txt", contentsURL: url)

        // Cold index, no hint: walks from the root.
        let cold = DirectoryIndex(session: session)
        let info = try await cold.directoryInfo(dirId: c.dirId!)
        XCTAssertEqual(info, DirectoryIndex.DirInfo(parentDirId: b.dirId!, name: "c"))
        // Hint: seeds from the parent embedded in the id.
        let hinted = DirectoryIndex(session: session)
        let viaHint = try await hinted.directoryInfo(dirId: c.dirId!, hintParent: b.dirId!)
        XCTAssertEqual(viaHint?.name, "c")
        // A wrong hint still falls back to the walk.
        let wrongHint = try await DirectoryIndex(session: session).directoryInfo(dirId: c.dirId!, hintParent: "")
        XCTAssertEqual(wrongHint?.parentDirId, b.dirId!)
        let missing = try await cold.directoryInfo(dirId: "no-such-dir")
        XCTAssertNil(missing)

        let rootNode = try await cold.node(for: .root)
        XCTAssertNil(rootNode)
        let dirNode = try await cold.node(for: .directory(dirId: b.dirId!, parentDirId: a.dirId!))
        XCTAssertEqual(dirNode?.cleartextName, "b")
        XCTAssertEqual(dirNode?.kind, .directory)
        XCTAssertEqual(dirNode?.parentDirId, a.dirId!)
        let missingDir = try await cold.node(for: .directory(dirId: "nope", parentDirId: ""))
        XCTAssertNil(missingDir)
        let fileNode = try await cold.node(for: .of(file))
        XCTAssertEqual(fileNode?.cleartextName, "f.txt")
        let notAFile = try await cold.file(parentDirId: a.dirId!, cipherName: b.cipherName)
        XCTAssertNil(notAFile, "folders are never returned as files")
    }
}

