@testable import CryptoMakoShared
import Foundation
import XCTest

/// vaults.json must survive files written by other/newer builds: fractional-second dates,
/// missing optional fields, and unknown keys (kept on save).
final class VaultProfilesCodingTests: XCTestCase {
    private func decode(_ json: String) throws -> VaultProfilesStore {
        try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: Data(json.utf8))
    }

    func testFractionalAndPlainDatesDecode() throws {
        let store = try decode(#"{"version":1,"profiles":[{"id":"a","name":"A","addedAt":"2026-12-15T21:00:00.123Z"},{"id":"b","name":"B","addedAt":"2026-12-15T21:00:00Z"}]}"#)
        XCTAssertEqual(store.profiles.map(\.addedAt), [Date(timeIntervalSince1970: 1_797_368_400), Date(timeIntervalSince1970: 1_797_368_400)])
        let out = String(decoding: try JSONEncoder.vaultProfiles.encode(store), as: UTF8.self)
        XCTAssertFalse(out.contains(".123"), "always written as whole seconds (desktop decoders reject fractions)")
    }

    func testMissingOptionalFieldsUseDefaults() throws {
        let store = try decode(#"{"profiles":[{"id":"a","name":"A"}]}"#)
        XCTAssertEqual(store.version, VaultProfilesStore.currentVersion)
        let p = try XCTUnwrap(store.profiles.first)
        XCTAssertEqual(p.settings, VaultSettings())
        XCTAssertNil(p.domainIdentifier)
        XCTAssertFalse(p.usesLegacyStorage)
        XCTAssertEqual(p.addedAt, Date(timeIntervalSince1970: 0))
        XCTAssertEqual(try decode("{}").profiles, [])
    }

    func testIdAndNameStayRequired() {
        XCTAssertThrowsError(try decode(#"{"profiles":[{"name":"A"}]}"#), "a profile without id can't find its Keychain items")
        XCTAssertThrowsError(try decode(#"{"profiles":[{"id":"a"}]}"#))
    }

    func testBadDateFallsBackInsteadOfLosingTheList() throws {
        let store = try decode(#"{"profiles":[{"id":"a","name":"A","addedAt":"yesterday"}]}"#)
        XCTAssertEqual(store.profiles.first?.addedAt, Date(timeIntervalSince1970: 0))
    }

    func testUnknownKeysSurviveSaveAndLoad() throws {
        let json = #"{"version":1,"futureTop":{"x":[1,true,null]},"profiles":[{"id":"a","name":"A","finderName":"CryptoMako - A","addedAt":"2026-12-15T21:00:00Z"}]}"#
        var store = try decode(json)
        XCTAssertEqual(store.profiles[0].finderName, "CryptoMako - A", "finderName is a known field now")
        store.profiles[0].extraFields["futureProfileKey"] = .bool(true)
        store.profiles[0].name = "Renamed"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vp-\(UUID().uuidString)/vaults.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.save(to: url)
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertNotNil(raw?["futureTop"])
        let profile = (raw?["profiles"] as? [[String: Any]])?.first
        XCTAssertEqual(profile?["finderName"] as? String, "CryptoMako - A")
        XCTAssertEqual(profile?["name"] as? String, "Renamed", "known keys always win over extras")
        XCTAssertEqual(profile?["futureProfileKey"] as? Bool, true)
        XCTAssertEqual(VaultProfilesStore.load(from: url), store)
    }

    func testRoundTripOfNewProfileIsStable() throws {
        let store = VaultProfilesStore(profiles: [VaultProfile(name: "A", settings: VaultSettings(endpoint: "https://e", bucket: "b", accessKey: "k"), domainIdentifier: "cryptomako.ios.x")])
        let data = try JSONEncoder.vaultProfiles.encode(store)
        XCTAssertEqual(try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: data), store)
    }
}
