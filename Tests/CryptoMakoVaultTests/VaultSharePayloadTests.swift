import XCTest
@testable import CryptoMakoShared

final class VaultSharePayloadTests: XCTestCase {
    private let sample = VaultSharePayload(
        name: "kapps1",
        endpoint: "https://s3.example.com",
        region: "eu-west-1",
        bucket: "my-bucket",
        prefix: "vaults/kapps1/",
        pathStyle: true,
        accessKeyId: "AKIAEXAMPLE",
        secretAccessKey: "not-a-real-secret/+=",
        vaultPassword: "cryptomako-ios-interop-not-a-secret"
    )

    private func text(_ json: String) -> String {
        VaultSharePayload.textPrefix + VaultSharePayload.base64URLEncode(Data(json.utf8))
    }

    func testExactPrefix() {
        XCTAssertEqual(VaultSharePayload.textPrefix, "cryptomako-vault:1:")
        XCTAssertTrue(sample.text.hasPrefix("cryptomako-vault:1:"))
    }

    func testBodyIsBase64URLWithoutPadding() {
        let body = String(sample.text.dropFirst("cryptomako-vault:1:".count))
        XCTAssertFalse(body.contains("="))
        XCTAssertFalse(body.contains("+"))
        XCTAssertFalse(body.contains("/"))
        XCTAssertNotNil(VaultSharePayload.base64URLDecode(body))
    }

    func testRoundTrip() throws {
        XCTAssertEqual(try VaultSharePayload.decode(sample.text), sample)
    }

    func testJSONKeysMatchSpec() throws {
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: sample.jsonData()) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["v", "name", "endpoint", "region", "bucket", "prefix", "pathStyle",
                                      "accessKeyId", "secretAccessKey", "vaultPassword"])
        XCTAssertEqual(obj["v"] as? Int, 1)
        XCTAssertEqual(obj["vaultPassword"] as? String, "cryptomako-ios-interop-not-a-secret")
        XCTAssertNil(obj["password"])
        XCTAssertEqual(obj["pathStyle"] as? Bool, true)
    }

    func testDecodesKnownString() throws {
        // Built by hand from the spec, as another platform would.
        let json = #"{"v":1,"name":"Team","endpoint":"https://minio.local:9000","region":"auto","bucket":"b","prefix":"p/","pathStyle":false,"accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw"}"#
        let p = try VaultSharePayload.decode(text(json))
        XCTAssertEqual(p.name, "Team")
        XCTAssertEqual(p.region, "auto")
        XCTAssertEqual(p.prefix, "p/")
        XCTAssertFalse(p.pathStyle)
        XCTAssertEqual(p.vaultPassword, "pw")
    }

    func testDefaultsWhenOptionalFieldsMissing() throws {
        let json = #"{"v":1,"name":"N","endpoint":"https://e","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw"}"#
        let p = try VaultSharePayload.decode(text(json))
        XCTAssertEqual(p.prefix, "")
        XCTAssertEqual(p.region, "us-east-1")
        XCTAssertTrue(p.pathStyle)
    }

    func testEmptyRegionFallsBackToDefault() throws {
        let json = #"{"v":1,"endpoint":"https://e","region":"","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw"}"#
        XCTAssertEqual(try VaultSharePayload.decode(text(json)).region, "us-east-1")
    }

    func testUnknownFieldsIgnored() throws {
        let json = #"{"v":1,"name":"N","endpoint":"https://e","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw","future":{"x":[1,2]},"id":"abc"}"#
        XCTAssertEqual(try VaultSharePayload.decode(text(json)).bucket, "b")
    }

    func testRejectsNewerVersions() {
        let json = #"{"v":2,"endpoint":"https://e","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw"}"#
        XCTAssertThrowsError(try VaultSharePayload.decode(text(json))) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try VaultSharePayload.decode("cryptomako-vault:2:abcd")) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .unsupportedVersion(2))
        }
    }

    func testRejectsMissingRequiredFields() {
        for key in ["endpoint", "bucket", "accessKeyId", "secretAccessKey", "vaultPassword"] {
            var obj: [String: Any] = ["v": 1, "endpoint": "https://e", "bucket": "b", "accessKeyId": "ak",
                                      "secretAccessKey": "sk", "vaultPassword": "pw"]
            obj.removeValue(forKey: key)
            let data = try! JSONSerialization.data(withJSONObject: obj)
            let t = VaultSharePayload.textPrefix + VaultSharePayload.base64URLEncode(data)
            XCTAssertThrowsError(try VaultSharePayload.decode(t), key) {
                XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .missingField(key))
                XCTAssertTrue(($0 as? LocalizedError)?.errorDescription?.contains(key) == true)
            }
        }
    }

    func testRejectsOldPasswordKey() {
        let json = #"{"v":1,"endpoint":"https://e","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","password":"pw"}"#
        XCTAssertThrowsError(try VaultSharePayload.decode(text(json))) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .missingField("vaultPassword"))
        }
    }

    func testRejectsMissingVersionAndWrongTypes() {
        XCTAssertThrowsError(try VaultSharePayload.decode(text(#"{"endpoint":"https://e"}"#))) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .missingField("v"))
        }
        let badPath = #"{"v":1,"endpoint":"https://e","bucket":"b","accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw","pathStyle":"yes"}"#
        XCTAssertThrowsError(try VaultSharePayload.decode(text(badPath))) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .wrongType("pathStyle"))
        }
        let badBucket = #"{"v":1,"endpoint":"https://e","bucket":5,"accessKeyId":"ak","secretAccessKey":"sk","vaultPassword":"pw"}"#
        XCTAssertThrowsError(try VaultSharePayload.decode(text(badBucket))) {
            XCTAssertEqual($0 as? VaultSharePayload.DecodeError, .wrongType("bucket"))
        }
    }

    func testRejectsGarbage() {
        for bad in ["", "hello", "https://example.com", "cryptomako-vault:1:", "cryptomako-vault:x:abc",
                    "cryptomako-vault:1:!!!!", text("[1,2]"), text("not json")] {
            XCTAssertThrowsError(try VaultSharePayload.decode(bad), bad)
        }
    }

    func testAcceptsWhitespaceAndPaddingAndRawJSON() throws {
        let padded = sample.text + "=="
        XCTAssertEqual(try VaultSharePayload.decode("  \n" + padded + "\n"), sample)
        let raw = String(decoding: sample.jsonData(), as: UTF8.self)
        XCTAssertEqual(try VaultSharePayload.decode(raw), sample)
        XCTAssertEqual(try VaultSharePayload.decode(sample.text.uppercasedPrefixOnly()), sample)
    }

    func testFromSettingsAndBack() throws {
        var settings = VaultSettings(endpoint: "https://e", region: "auto", bucket: "b", prefix: "p", accessKey: "ak")
        let p = VaultSharePayload(name: "V", settings: settings, secretKey: "sk", password: "pw")
        XCTAssertEqual(p.prefix, "p/")
        XCTAssertTrue(p.pathStyle)
        let back = try VaultSharePayload.decode(p.text).settings
        XCTAssertEqual(back.endpoint, "https://e")
        XCTAssertEqual(back.region, "auto")
        XCTAssertEqual(back.bucket, "b")
        XCTAssertEqual(back.normalizedPrefix, "p/")
        XCTAssertEqual(back.accessKey, "ak")
        XCTAssertEqual(back.storageMode, .s3)
        XCTAssertNil(back.extraFields["pathStyle"])

        settings.extraFields["pathStyle"] = .bool(false)
        let vh = VaultSharePayload(name: "V", settings: settings, secretKey: "sk", password: "pw")
        XCTAssertFalse(vh.pathStyle)
        XCTAssertEqual(vh.settings.extraFields["pathStyle"], .bool(false))
        XCTAssertEqual(vh.importNotes.count, 1)
    }

    func testImportNameAddsNumberWhenTaken() {
        var p = sample
        XCTAssertEqual(p.importName(others: []), "kapps1")
        XCTAssertEqual(p.importName(others: ["kapps1"]), "kapps1 2")
        XCTAssertEqual(p.importName(others: ["kapps1", "KAPPS1 2"]), "kapps1 3")
        p.name = "a/b"
        XCTAssertEqual(p.importName(others: []), "a-b")
        p.name = ""
        XCTAssertEqual(p.importName(others: []), "my-bucket-kapps1")
    }

    func testHTTPEndpointNote() {
        var p = sample
        p.endpoint = "http://10.0.0.5:9000"
        XCTAssertTrue(p.importNotes.contains { $0.contains("https") })
        XCTAssertTrue(sample.importNotes.isEmpty)
    }
}

private extension String {
    /// "CRYPTOMAKO-VAULT:1:" + unchanged body: the scheme is case-insensitive, the body isn't.
    func uppercasedPrefixOnly() -> String {
        let n = "cryptomako-vault:1:".count
        return prefix(n).uppercased() + dropFirst(n)
    }
}
