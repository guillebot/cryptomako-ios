import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import XCTest

@testable import CryptoMakoFileProviderKit

/// The extension's own unlock path (no injected session): which vault a domain serves,
/// and every way it must fail closed with notAuthenticated instead of guessing.
final class FPVaultIndexTests: XCTestCase {
    private var scratch: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var accounts: [String] = []

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cm-fpi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        suite = "cm-fpi-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDownWithError() throws {
        for account in accounts { CredentialStore.delete(account: account, useAccessGroup: false) }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: scratch)
    }

    private var profilesURL: URL { scratch.appendingPathComponent("vaults.json") }

    private func index(domain: String) -> VaultIndex {
        VaultIndex(domainIdentifier: domain, changesDirectory: scratch.appendingPathComponent("changes"),
                   profilesURL: profilesURL, markerDefaults: defaults)
    }

    private func save(_ profiles: [VaultProfile]) throws {
        try VaultProfilesStore(profiles: profiles).save(to: profilesURL)
    }

    private func keychain(_ value: String, _ account: String) throws {
        accounts.append(account)
        try CredentialStore.save(value, account: account, useAccessGroup: false)
    }

    private func expectNotAuthenticated(_ index: VaultIndex, file: StaticString = #filePath, line: UInt = #line) async {
        await expectFPError(.notAuthenticated, file: file, line: line) { try await index.session() }
    }

    private func s3Profile(keepInFiles: Bool? = nil, noTraces: Bool? = nil, settings: VaultSettings? = nil) -> VaultProfile {
        var p = VaultProfile(
            name: "Work",
            settings: settings ?? VaultSettings(endpoint: "https://127.0.0.1:1", bucket: "b", prefix: "v", accessKey: "AK"),
            domainIdentifier: "cryptomako.ios.test-\(UUID().uuidString)"
        )
        p.keepInFilesWhenAppCloses = keepInFiles
        p.leaveNoTracesWhenLocked = noTraces
        return p
    }

    func testUnreadableVaultsJSONFailsClosed() async throws {
        try Data("{ not json".utf8).write(to: profilesURL)
        await expectNotAuthenticated(index(domain: "cryptomako.ios.any"))
    }

    func testOrphanDomainFailsClosed() async throws {
        try save([s3Profile()])
        await expectNotAuthenticated(index(domain: "cryptomako.ios.someone-else"))
    }

    func testVaultThatMustBeUnlockedInTheAppFirst() async throws {
        let off = s3Profile(keepInFiles: false)
        let noTraces = s3Profile(keepInFiles: true, noTraces: true)
        try save([off, noTraces])
        XCTAssertFalse(noTraces.staysInFilesWhenAppCloses, "Leave no traces forces Keep in Files off")
        await expectNotAuthenticated(index(domain: off.domainIdentifier!))
        await expectNotAuthenticated(index(domain: noTraces.domainIdentifier!))
        // Unlocked in the app since boot: gets past that gate, then stops at the Keychain.
        AppUnlockMarker.markUnlocked(vaultID: off.id, store: defaults)
        XCTAssertTrue(AppUnlockMarker.isUnlockedInApp(vaultID: off.id, store: defaults))
        await expectNotAuthenticated(index(domain: off.domainIdentifier!))
    }

    func testMissingPasswordFailsClosed() async throws {
        let p = s3Profile()
        try save([p])
        await expectNotAuthenticated(index(domain: p.domainIdentifier!))
    }

    func testLocalVaultsAreNeverServedToFiles() async throws {
        let p = s3Profile(settings: VaultSettings(storageMode: .local, localVaultPath: scratch.path))
        try save([p])
        try keychain("pw-local", p.passwordAccount)
        await expectNotAuthenticated(index(domain: p.domainIdentifier!))
    }

    func testIncompleteSettingsFailClosed() async throws {
        let p = s3Profile(settings: VaultSettings(endpoint: "https://s3.example.invalid", bucket: "", accessKey: "AK"))
        try save([p])
        try keychain("pw", p.passwordAccount)
        await expectNotAuthenticated(index(domain: p.domainIdentifier!))
    }

    func testMissingSecretKeyFailsClosed() async throws {
        let p = s3Profile()
        try save([p])
        try keychain("pw", p.passwordAccount)
        await expectNotAuthenticated(index(domain: p.domainIdentifier!))
    }

    func testUnreachableS3FailsClosed() async throws {
        // Loopback port 1: connection refused at once, no real network.
        let p = s3Profile()
        try save([p])
        try keychain("pw", p.passwordAccount)
        try keychain("secret", p.secretKeyAccount)
        await expectNotAuthenticated(index(domain: p.domainIdentifier!))
    }

    func testCachedAnchorIsNilBeforeUnlockAndInvalidateDropsTheSession() async throws {
        let h = try await FPHarness.make()
        defer { h.cleanUp() }
        let none = await h.index.cachedAnchor()
        XCTAssertNil(none)
        _ = try await h.index.session()
        _ = try await h.index.session()
        XCTAssertEqual(h.unlockCount.value, 1, "the unlocked session is reused")
        await h.index.invalidateListing()
        _ = try await h.index.session()
        XCTAssertEqual(h.unlockCount.value, 1, "dropping listings keeps the session")
        await h.index.invalidate()
        _ = try await h.index.session()
        XCTAssertEqual(h.unlockCount.value, 2, "invalidate (lock / domain teardown) unlocks again")
        h.ext.invalidate()
        // invalidate() hops to the actor; the next call must unlock again.
        for _ in 0..<50 where h.unlockCount.value == 2 {
            _ = try await h.index.session()
            if h.unlockCount.value == 2 { try await Task.sleep(nanoseconds: 10_000_000) }
        }
        XCTAssertEqual(h.unlockCount.value, 3)
        await h.index.retire("x")
        let retired = await h.index.takeRetired()
        XCTAssertEqual(retired, ["x"])
        let again = await h.index.takeRetired()
        XCTAssertTrue(again.isEmpty)
    }

    func testErrorCodesAreLoggedWithoutDescriptions() {
        XCTAssertEqual(logErrorCode(NSFileProviderError(.notAuthenticated)), "[\(NSFileProviderErrorDomain)#\(NSFileProviderError.Code.notAuthenticated.rawValue)]")
        let code = logErrorCode(VaultError.alreadyExists("Secret Folder"))
        XCTAssertFalse(code.contains("Secret"), "public log fields never carry cleartext names")
    }
}

