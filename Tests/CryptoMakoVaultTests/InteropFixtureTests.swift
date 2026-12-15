import CryptoMakoS3
@testable import CryptoMakoShared
import Foundation
import XCTest

@testable import CryptoMakoVault

/// Cross-platform interop: vaults made by the Linux CLI, the macOS app and this iOS app
/// (fixtures/interop, shared with github.com/guillebot/cryptomako fixtures/interop) must
/// unlock and decrypt to the golden tree with the iOS crypto path, and every platform's
/// vaults.json sample must decode with the iOS decoder.
final class InteropFixtureTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/interop")

    static let longName = String(repeating: "n", count: 180) + ".txt"
    static let tinyPNG: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
    ]
    /// The golden tree (fixtures/expected-ls.txt) with contents, as in linux/internal/vault/golden.go.
    static let golden: [(String, Data)] = [
        ("/hello.txt", Data("hello cryptomako\n".utf8)),
        ("/café résumé.txt", Data("unicode filename check\n".utf8)),
        ("/" + longName, Data("shortened-name check\n".utf8)),
        ("/notes/todo.md", Data("buy milk\nwalk the dog\n".utf8)),
        ("/bin/tiny.png", Data(tinyPNG)),
    ]

    private func password(_ platform: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent("\(platform)/PASSWORD.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func unlock(_ platform: String, password override: String? = nil) async throws -> VaultSession {
        let vault = Self.root.appendingPathComponent("\(platform)/vault")
        guard FileManager.default.fileExists(atPath: vault.appendingPathComponent("vault.cryptomator").path) else {
            throw XCTSkip("fixtures/interop/\(platform)/vault missing")
        }
        return try await VaultSession.unlock(
            location: .local(),
            passphrase: override ?? password(platform),
            store: DirectoryObjectStore(root: vault)
        )
    }

    private func assertGoldenTree(_ platform: String) async throws {
        let session = try await unlock(platform)
        XCTAssertEqual(session.config.format, 8, platform)
        let listed = try await session.listRecursive(at: "/", maxEntries: 100)
        let files = Set(listed.filter { $0.1.kind == .file }.map(\.0))
        let dirs = Set(listed.filter { $0.1.kind == .directory }.map { $0.0.hasSuffix("/") ? String($0.0.dropLast()) : $0.0 })
        XCTAssertEqual(files, Set(Self.golden.map(\.0)), "\(platform): cleartext file names")
        XCTAssertEqual(dirs, ["/notes", "/bin"], "\(platform): cleartext folder names")
        for (path, expected) in Self.golden {
            let data = try await session.cat(cleartextPath: path)
            XCTAssertEqual(data, expected, "\(platform): contents of \(path)")
        }
        // The bucket only ever sees ciphertext names.
        let enumerator = FileManager.default.enumerator(atPath: Self.root.appendingPathComponent("\(platform)/vault").path)
        let onDisk = (enumerator?.allObjects as? [String]) ?? []
        for name in ["hello", "café", "notes", "todo", "tiny", "nnnnnnnn"] {
            XCTAssertFalse(onDisk.contains { $0.lowercased().contains(name) }, "\(platform): cleartext \(name) on disk")
        }
    }

    func testLinuxVaultDecryptsOnIOS() async throws { try await assertGoldenTree("linux") }
    func testMacOSVaultDecryptsOnIOS() async throws { try await assertGoldenTree("macos") }
    func testIOSVaultDecryptsOnIOS() async throws { try await assertGoldenTree("ios") }
    /// Windows before 1.2.7 wrote names without base64 "=" padding (main repo fixture).
    func testUnpaddedNamesVaultDecryptsOnIOS() async throws { try await assertGoldenTree("unpadded-names") }

    /// dirid.c9r forms per platform fixture: the iOS fixture is on spec (encrypted, root
    /// = encrypted ""); older fixtures may hold plaintext or empty ones, which still read.
    func testDirIdBackupsReadOnEveryFixture() async throws {
        for platform in ["linux", "macos", "ios", "unpadded-names"] {
            let session = try await unlock(platform)
            var forms: [DirIdBackup.Form] = [try await session.directoryIdBackup(forDirId: "")]
            for dir in try await session.list(dirId: "") where dir.kind == .directory {
                forms.append(try await session.directoryIdBackup(forDirId: dir.dirId!))
            }
            for form in forms {
                switch form {
                case .empty, .plaintext, .encrypted: break
                default: XCTFail("\(platform): unexpected dirid.c9r form \(form)")
                }
            }
            if platform == "ios" {
                XCTAssertEqual(forms.first, .encrypted(""), "iOS root dirid.c9r is encrypted empty content")
                XCTAssertTrue(forms.dropFirst().allSatisfy { if case .encrypted = $0 { return true } else { return false } },
                              "iOS subfolder dirid.c9r are encrypted: \(forms)")
            }
        }
    }

    func testWrongPasswordFailsForEveryPlatformVault() async throws {
        for platform in ["linux", "macos", "ios", "unpadded-names"] {
            do {
                _ = try await unlock(platform, password: "definitely-wrong")
                XCTFail("\(platform) unlocked with a wrong password")
            } catch is XCTSkip {
                continue
            } catch {
                guard case VaultError.unlockFailed = error else { return XCTFail("\(platform): \(error)") }
            }
        }
    }

    // MARK: vaults.json samples

    private func decodeSample(_ name: String) throws -> VaultProfilesStore {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("vaults-json/\(name).json"))
        return try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: data)
    }

    func testEveryPlatformVaultsJSONDecodes() throws {
        for name in ["linux", "macos", "windows", "minimal"] {
            let store = try decodeSample(name)
            XCTAssertEqual(store.profiles.count, 1, name)
            let p = try XCTUnwrap(store.profiles.first)
            XCTAssertTrue(p.settings.isComplete, "\(name): settings")
            XCTAssertEqual(p.settings.bucket, "vault", name)
        }
    }

    func testWindowsFractionalDateAndExtrasSurvive() throws {
        let store = try decodeSample("windows")
        let p = store.profiles[0]
        XCTAssertEqual(p.addedAt, ISO8601DateFormatter().date(from: "2026-12-15T21:19:07Z"))
        XCTAssertEqual(p.extraFields["removeFromMacWhenLocked"], .bool(true))
        XCTAssertNotNil(store.extraFields["defaultVaultID"])
        let back = try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: JSONEncoder.vaultProfiles.encode(store))
        XCTAssertEqual(back, store, "re-encoding keeps unknown profile/top-level keys")
    }

    func testMacOSFinderNameIsKept() throws {
        let p = try decodeSample("macos").profiles[0]
        XCTAssertEqual(p.finderName, "CryptoMako - Home")
        XCTAssertEqual(p.filesName, "CryptoMako - Home")
        XCTAssertEqual(p.domainIdentifier, "6B1D7E0A-3C1F-4C55-9B7A-2F0E9D1C4A11",
                       "decodes, but it is not a cryptomako.ios.* domain; iOS never reads desktop vaults.json")
    }

    func testMinimalUsesDefaults() throws {
        let p = try decodeSample("minimal").profiles[0]
        XCTAssertEqual(p.settings.storageMode, .s3)
        XCTAssertEqual(p.settings.region, "us-east-1")
        XCTAssertFalse(p.usesLegacyStorage)
        XCTAssertNil(p.domainIdentifier)
    }

    // MARK: iOS fixture generator (opt-in)

    /// CRYPTOMAKO_WRITE_IOS_FIXTURE=1 swift test --filter InteropFixtureTests/testWriteIOSFixture
    /// writes fixtures/interop/ios/vault with the golden tree (refuses to overwrite).
    func testWriteIOSFixture() async throws {
        guard ProcessInfo.processInfo.environment["CRYPTOMAKO_WRITE_IOS_FIXTURE"] == "1" else {
            throw XCTSkip("set CRYPTOMAKO_WRITE_IOS_FIXTURE=1 to regenerate the iOS interop vault")
        }
        let vault = Self.root.appendingPathComponent("ios/vault")
        guard !FileManager.default.fileExists(atPath: vault.path) else {
            throw XCTSkip("fixtures/interop/ios/vault already exists; delete it first to regenerate")
        }
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let session = try await VaultCreator.create(
            store: DirectoryObjectStore(root: vault), location: .local(), passphrase: try password("ios")
        )
        var dirIds: [String: String] = ["": ""]
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("ios-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for (path, data) in Self.golden {
            let parts = path.split(separator: "/").map(String.init)
            let folder = parts.dropLast().joined(separator: "/")
            if dirIds[folder] == nil {
                let node = try await session.createDirectory(parentDirId: "", cleartextName: folder)
                dirIds[folder] = try XCTUnwrap(node.dirId)
            }
            let file = scratch.appendingPathComponent(UUID().uuidString)
            try data.write(to: file)
            _ = try await session.createOrOverwriteFile(parentDirId: dirIds[folder]!, cleartextName: parts.last!, contentsURL: file)
        }
    }
}
