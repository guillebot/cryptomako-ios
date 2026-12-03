import CryptomatorCryptoLib
import CryptoMakoS3
import XCTest

@testable import CryptoMakoVault

// MARK: - Scrypt cap (N <= 2^20 power of two, 1 <= r <= 16; matches desktop)

final class MasterkeyScryptLimitsTests: XCTestCase {
    private func masterkeyJSON(n: Any?, r: Any?) throws -> Data {
        var obj: [String: Any] = [
            "version": 999,
            "scryptSalt": "N9cFzgtT9Mc=",
            "primaryMasterKey": "AAAA",
            "hmacMasterKey": "AAAA",
            "versionMac": "AAAA",
        ]
        if let n { obj["scryptCostParam"] = n }
        if let r { obj["scryptBlockSize"] = r }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    private func assertRejected(n: Any?, r: Any?, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = try masterkeyJSON(n: n, r: r)
        XCTAssertThrowsError(try MasterkeyScryptLimits.validate(masterkeyFileData: data), file: file, line: line) { error in
            guard case VaultError.unsupportedScryptParameters = error else {
                return XCTFail("expected unsupportedScryptParameters, got \(error)", file: file, line: line)
            }
        }
    }

    func testAcceptsCommonAndBoundaryValues() throws {
        for (n, r) in [(32768, 8), (16, 8), (2, 1), (1 << 20, 16), (1 << 17, 8)] {
            XCTAssertNoThrow(try MasterkeyScryptLimits.validate(masterkeyFileData: masterkeyJSON(n: n, r: r)), "N=\(n) r=\(r)")
        }
    }

    func testLimitsMatchDesktop() {
        XCTAssertEqual(MasterkeyScryptLimits.maxCostParam, 1_048_576)
        XCTAssertEqual(MasterkeyScryptLimits.minCostParam, 2)
        XCTAssertEqual(MasterkeyScryptLimits.maxBlockSize, 16)
        XCTAssertEqual(MasterkeyScryptLimits.minBlockSize, 1)
    }

    func testRejectsCostOutOfRangeOrNotPowerOfTwo() throws {
        for n in [1 << 21, 1 << 30, 1, 0, -2, 3, 1000, (1 << 20) + 1, (1 << 20) - 1] {
            try assertRejected(n: n, r: 8)
        }
    }

    func testRejectsBlockSizeOutOfRange() throws {
        for r in [0, -1, 17, 1024] {
            try assertRejected(n: 32768, r: r)
        }
    }

    func testRejectsMissingOrNonIntegerParams() throws {
        try assertRejected(n: nil, r: 8)
        try assertRejected(n: 32768, r: nil)
        try assertRejected(n: "32768", r: 8)
        try assertRejected(n: 32768.5, r: 8)
        try assertRejected(n: 1e30, r: 8)
        try assertRejected(n: true, r: 8)
    }

    func testNonJSONFailsClosedAsUnlockFailed() {
        XCTAssertThrowsError(try MasterkeyScryptLimits.validate(masterkeyFileData: Data("nope".utf8))) { error in
            guard case VaultError.unlockFailed = error else { return XCTFail("got \(error)") }
        }
    }

    /// A tampered masterkey with N=2^30 must be refused before scrypt runs
    /// (running it would take ~1 TiB of memory, so this test would hang/crash).
    func testUnlockRejectsTamperedCostBeforeScrypt() async throws {
        let masterkey = try Masterkey.createNew()
        let masterJSON = try MasterkeyFile.lock(
            masterkey: masterkey,
            vaultVersion: 999,
            passphrase: "pass",
            scryptCostParam: 16
        )
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: masterJSON) as? [String: Any])
        obj["scryptCostParam"] = 1 << 30
        let tampered = try JSONSerialization.data(withJSONObject: obj)
        let token = try VaultJWT.sign(
            header: ["alg": "HS256", "kid": "masterkeyfile:masterkey.cryptomator"],
            payload: ["format": 8, "cipherCombo": "SIV_GCM", "shorteningThreshold": 220],
            rawKey: masterkey.rawKey
        )
        let store = InMemoryStore(objects: [
            "vault.cryptomator": Data(token.utf8),
            "masterkey.cryptomator": tampered,
        ])
        do {
            _ = try await VaultSession.unlock(location: .local(), passphrase: "pass", store: store)
            XCTFail("expected unsupportedScryptParameters")
        } catch VaultError.unsupportedScryptParameters(let n, let r) {
            XCTAssertEqual(n, 1 << 30)
            XCTAssertEqual(r, 8)
        }
    }

    func testUnlockRejectsTamperedBlockSize() async throws {
        let masterkey = try Masterkey.createNew()
        let masterJSON = try MasterkeyFile.lock(
            masterkey: masterkey,
            vaultVersion: 999,
            passphrase: "pass",
            scryptCostParam: 16
        )
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: masterJSON) as? [String: Any])
        obj["scryptBlockSize"] = 4096
        let token = try VaultJWT.sign(
            header: ["alg": "HS256", "kid": "masterkeyfile:masterkey.cryptomator"],
            payload: ["format": 8, "cipherCombo": "SIV_GCM", "shorteningThreshold": 220],
            rawKey: masterkey.rawKey
        )
        let store = InMemoryStore(objects: [
            "vault.cryptomator": Data(token.utf8),
            "masterkey.cryptomator": try JSONSerialization.data(withJSONObject: obj),
        ])
        do {
            _ = try await VaultSession.unlock(location: .local(), passphrase: "pass", store: store)
            XCTFail("expected unsupportedScryptParameters")
        } catch VaultError.unsupportedScryptParameters {
            // expected
        }
    }
}

// MARK: - Name validation (empty . .. / NUL control chars; matches desktop)

final class VaultNameValidatorTests: XCTestCase {
    func testAcceptsOrdinaryNames() {
        for name in ["a", "hello.txt", "...", ".hidden", "..x", "café résumé.txt", "a b", "x:y*z?", "back\\slash", "😀.png"] {
            XCTAssertTrue(VaultNameValidator.isValid(name), name)
        }
    }

    func testRejectsUnsafeNames() {
        var bad = ["", ".", "..", "/", "a/b", "/etc", "a\u{0}b", "\u{0}", "tab\tname", "line\nbreak", "cr\r", "esc\u{1B}", "del\u{7F}", "c1\u{80}", "c1\u{9F}", "\u{85}nel"]
        for v in UInt32(0)...0x1F { bad.append("x\(Character(Unicode.Scalar(v)!))y") }
        for v in UInt32(0x7F)...0x9F { bad.append("x\(Character(Unicode.Scalar(v)!))y") }
        for name in bad {
            XCTAssertFalse(VaultNameValidator.isValid(name), name.debugDescription)
        }
    }

    func testBoundaryJustOutsideControlRangesIsAllowed() {
        XCTAssertTrue(VaultNameValidator.isValid("x\u{20}y"))
        XCTAssertTrue(VaultNameValidator.isValid("x\u{7E}y"))
        XCTAssertTrue(VaultNameValidator.isValid("x\u{A0}y"))
    }

    private func makeSession(store: InMemoryStore) async throws -> (VaultSession, Cryptor) {
        let masterkey = try Masterkey.createNew()
        let masterJSON = try MasterkeyFile.lock(
            masterkey: masterkey,
            vaultVersion: 999,
            passphrase: "pass",
            scryptCostParam: 16
        )
        let token = try VaultJWT.sign(
            header: ["alg": "HS256", "kid": "masterkeyfile:masterkey.cryptomator"],
            payload: ["format": 8, "cipherCombo": "SIV_GCM", "shorteningThreshold": 220],
            rawKey: masterkey.rawKey
        )
        store.objects["vault.cryptomator"] = Data(token.utf8)
        store.objects["masterkey.cryptomator"] = masterJSON
        let session = try await VaultSession.unlock(location: .local(), passphrase: "pass", store: store)
        return (session, Cryptor(masterkey: masterkey, scheme: .sivGcm))
    }

    func testListingSkipsInvalidDecryptedNames() async throws {
        let store = InMemoryStore(objects: [:])
        let (session, cryptor) = try await makeSession(store: store)
        let rootPrefix = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: cryptor, dirId: "")
        store.objects[rootPrefix + "dirid.c9r"] = Data()
        for name in ["ok.txt", "..", ".", "evil\u{0}.txt", "ctl\u{1}", "c1\u{85}"] {
            let enc = try cryptor.encryptFileName(name, dirId: Data()) + ".c9r"
            store.objects[rootPrefix + enc] = Data([0x00])
        }
        // A directory whose decrypted name is ".." must be skipped too.
        let encDir = try cryptor.encryptFileName("..", dirId: Data()) + ".c9r"
        store.objects[rootPrefix + "x" + encDir + "/dir.c9r"] = Data("child".utf8) // undecryptable, ignored
        let encDir2 = try cryptor.encryptFileName("ok-dir", dirId: Data()) + ".c9r"
        store.objects[rootPrefix + encDir2 + "/dir.c9r"] = Data("child-ok".utf8)

        let names = try await session.list(dirId: "").map(\.cleartextName)
        XCTAssertEqual(Set(names), ["ok.txt", "ok-dir"])

        let fileNames = try await session.listFileNames(dirId: "")
        XCTAssertEqual(fileNames, ["ok.txt"])
    }

    func testListingSkipsDirectoryNamedDotDot() async throws {
        let store = InMemoryStore(objects: [:])
        let (session, cryptor) = try await makeSession(store: store)
        let rootPrefix = try DirLayout.ciphertextDirectoryPrefix(prefix: "", cryptor: cryptor, dirId: "")
        store.objects[rootPrefix + "dirid.c9r"] = Data()
        let enc = try cryptor.encryptFileName("..", dirId: Data()) + ".c9r"
        store.objects[rootPrefix + enc + "/dir.c9r"] = Data("child".utf8)
        let names = try await session.list(dirId: "")
        XCTAssertTrue(names.isEmpty, "got \(names.map(\.cleartextName))")
        let lookup = try await session.existingDirectoryId(parentDirId: "", cleartextName: "..")
        XCTAssertNil(lookup)
    }

    func testWritesRejectInvalidNames() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cryptomako-names-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try VaultFixture.create(at: root, passphrase: "pw")
        let session = try await VaultSession.unlock(
            location: .local(prefix: ""),
            passphrase: "pw",
            store: DirectoryObjectStore(root: root)
        )
        let clear = root.appendingPathComponent("payload.txt")
        try Data("x".utf8).write(to: clear)

        for name in ["", "  ", ".", "..", " .. ", "a/b", "nul\u{0}", "bell\u{7}", "del\u{7F}", "c1\u{9B}"] {
            do {
                _ = try await session.createDirectory(parentDirId: "", cleartextName: name)
                XCTFail("createDirectory accepted \(name.debugDescription)")
            } catch VaultError.invalidPath {
                // expected
            }
            do {
                _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: name, contentsURL: clear)
                XCTFail("createOrOverwriteFile accepted \(name.debugDescription)")
            } catch VaultError.invalidPath {
                // expected
            }
        }
        // Still allowed (Windows-only reserved chars are not rejected on iOS).
        _ = try await session.createOrOverwriteFile(parentDirId: "", cleartextName: "a:b?.txt", contentsURL: clear)
    }
}

// MARK: - S3 endpoint scheme policy (http:// only for injected sessions in DEBUG)

final class S3EndpointPolicyTests: XCTestCase {
    private let https = URL(string: "https://s3.example.com")!
    private let http = URL(string: "http://127.0.0.1:9000")!

    func testHTTPSAlwaysAllowed() {
        for injected in [true, false] {
            for allow in [true, false] {
                XCTAssertTrue(S3ObjectStore.isEndpointAllowed(https, sessionInjected: injected, allowInsecureInjected: allow))
            }
        }
    }

    func testReleasePolicyRejectsHTTPEvenWithInjectedSession() {
        XCTAssertFalse(S3ObjectStore.isEndpointAllowed(http, sessionInjected: true, allowInsecureInjected: false))
        XCTAssertFalse(S3ObjectStore.isEndpointAllowed(http, sessionInjected: false, allowInsecureInjected: false))
    }

    func testDebugPolicyAllowsHTTPOnlyForInjectedSession() {
        XCTAssertTrue(S3ObjectStore.isEndpointAllowed(http, sessionInjected: true, allowInsecureInjected: true))
        XCTAssertFalse(S3ObjectStore.isEndpointAllowed(http, sessionInjected: false, allowInsecureInjected: true))
    }

    func testOtherSchemesRejected() {
        for raw in ["ftp://x", "file:///tmp/x", "s3://bucket", "ws://x"] {
            let url = URL(string: raw)!
            XCTAssertFalse(S3ObjectStore.isEndpointAllowed(url, sessionInjected: true, allowInsecureInjected: true), raw)
        }
    }

    func testDebugFlagMatchesBuildConfiguration() {
        #if DEBUG
        XCTAssertTrue(S3ObjectStore.allowsInsecureInjectedSession)
        #else
        XCTAssertFalse(S3ObjectStore.allowsInsecureInjectedSession)
        #endif
    }
}
