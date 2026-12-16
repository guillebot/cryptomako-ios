import Foundation

/// The cross-platform "Share vault" payload (CryptoMako for Mac 1.2.11 format).
///
/// Spec: https://github.com/guillebot/cryptomako/blob/main/docs/vault-share-format.md
///
/// Text form (QR and copy): `cryptomako-vault:1:<base64url, no padding, of UTF-8 JSON>`.
/// JSON keys: v, name, endpoint, region, bucket, prefix, pathStyle, accessKeyId,
/// secretAccessKey, vaultPassword. Required: name, endpoint, bucket. Missing v means 1
/// (any other value is rejected); missing prefix / region / pathStyle are "" / us-east-1 /
/// true; missing accessKeyId / secretAccessKey / vaultPassword are "". Unknown keys are
/// ignored. Test vectors: fixtures/vault-share/v1.json (copied from the main repo).
///
/// The payload holds the S3 secret and the vault password: never log it.
public struct VaultSharePayload: Equatable, Sendable {
    public static let currentVersion = 1
    /// Exact text prefix for version 1.
    public static let textPrefix = "cryptomako-vault:1:"
    static let scheme = "cryptomako-vault:"

    public static let defaultRegion = "us-east-1"
    public static let defaultPrefix = ""
    public static let defaultPathStyle = true

    public var name: String
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var prefix: String
    public var pathStyle: Bool
    public var accessKeyId: String
    public var secretAccessKey: String
    public var vaultPassword: String

    public init(
        name: String,
        endpoint: String,
        region: String = VaultSharePayload.defaultRegion,
        bucket: String,
        prefix: String = VaultSharePayload.defaultPrefix,
        pathStyle: Bool = VaultSharePayload.defaultPathStyle,
        accessKeyId: String,
        secretAccessKey: String,
        vaultPassword: String
    ) {
        self.name = name
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.prefix = prefix
        self.pathStyle = pathStyle
        self.accessKeyId = accessKeyId
        self.secretAccessKey = secretAccessKey
        self.vaultPassword = vaultPassword
    }

    public enum DecodeError: Error, LocalizedError, Equatable, Sendable {
        case notAVaultCode
        case unsupportedVersion(Int)
        case badEncoding
        case badJSON
        case missingField(String)
        case wrongType(String)

        public var errorDescription: String? {
            switch self {
            case .notAVaultCode:
                return "This isn't a CryptoMako vault code. It should start with \"cryptomako-vault:1:\"."
            case .unsupportedVersion(let v):
                return "This vault code uses format version \(v), which this version of CryptoMako can't read. Update CryptoMako and try again."
            case .badEncoding, .badJSON:
                return "This vault code is damaged or incomplete. Copy or scan it again."
            case .missingField(let key):
                return "This vault code is missing \"\(key)\", so the vault can't be added."
            case .wrongType(let key):
                return "This vault code has an invalid \"\(key)\" value."
            }
        }
    }

    // MARK: - Encode

    /// JSON object with every key, sorted, slashes unescaped.
    public func jsonData() -> Data {
        let object: [String: Any] = [
            "v": Self.currentVersion,
            "name": name,
            "endpoint": endpoint,
            "region": region,
            "bucket": bucket,
            "prefix": prefix,
            "pathStyle": pathStyle,
            "accessKeyId": accessKeyId,
            "secretAccessKey": secretAccessKey,
            "vaultPassword": vaultPassword,
        ]
        // Only strings, ints and bools: serialization can't fail.
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// `cryptomako-vault:1:<base64url>` — the QR content and the copied text.
    public var text: String {
        Self.textPrefix + Self.base64URLEncode(jsonData())
    }

    // MARK: - Decode

    /// Accepts the payload string (surrounding whitespace ignored) or, for pastes, the raw JSON.
    public static func decode(_ raw: String) throws -> VaultSharePayload {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{") {
            return try decodeJSON(Data(text.utf8))
        }
        guard text.lowercased().hasPrefix(scheme) else { throw DecodeError.notAVaultCode }
        let rest = text.dropFirst(scheme.count)
        guard let colon = rest.firstIndex(of: ":"), let version = Int(rest[rest.startIndex..<colon]) else {
            throw DecodeError.notAVaultCode
        }
        guard version == currentVersion else { throw DecodeError.unsupportedVersion(version) }
        let body = String(rest[rest.index(after: colon)...]).filter { !$0.isWhitespace }
        guard !body.isEmpty, let data = base64URLDecode(body) else { throw DecodeError.badEncoding }
        return try decodeJSON(data)
    }

    public static func decodeJSON(_ data: Data) throws -> VaultSharePayload {
        guard let any = try? JSONSerialization.jsonObject(with: data),
              let obj = any as? [String: Any]
        else { throw DecodeError.badJSON }

        if let v = obj["v"] {
            guard let n = v as? NSNumber, !isBool(n), let version = Int(exactly: n.doubleValue) else {
                throw DecodeError.wrongType("v")
            }
            guard version == currentVersion else { throw DecodeError.unsupportedVersion(version) }
        }
        // A missing "v" means version 1 (spec).

        func string(_ key: String, required: Bool, default def: String = "") throws -> String {
            guard let value = obj[key], !(value is NSNull) else {
                if required { throw DecodeError.missingField(key) }
                return def
            }
            guard let s = value as? String else { throw DecodeError.wrongType(key) }
            if required && s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw DecodeError.missingField(key)
            }
            return s
        }

        var pathStyle = defaultPathStyle
        if let value = obj["pathStyle"], !(value is NSNull) {
            guard let n = value as? NSNumber, isBool(n) else { throw DecodeError.wrongType("pathStyle") }
            pathStyle = n.boolValue
        }
        let region = try string("region", required: false, default: defaultRegion)

        return VaultSharePayload(
            name: try string("name", required: true),
            endpoint: try string("endpoint", required: true),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? defaultRegion : region,
            bucket: try string("bucket", required: true),
            prefix: try string("prefix", required: false, default: defaultPrefix),
            pathStyle: pathStyle,
            accessKeyId: try string("accessKeyId", required: false),
            secretAccessKey: try string("secretAccessKey", required: false),
            vaultPassword: try string("vaultPassword", required: false)
        )
    }

    private static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    // MARK: - base64url

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Lenient: also takes padded input or standard base64 characters.
    public static func base64URLDecode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.replacingOccurrences(of: "=", with: "")
        let rem = s.count % 4
        if rem == 1 { return nil }
        if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: s)
    }
}

// MARK: - App glue

extension VaultSharePayload {
    /// Builds the payload for an S3 vault. iOS always talks path-style; a pathStyle value
    /// imported from another platform is kept in `extraFields` and shared back as-is.
    public init(name: String, settings: VaultSettings, secretKey: String, password: String) {
        var pathStyle = Self.defaultPathStyle
        if case .bool(let b)? = settings.extraFields["pathStyle"] { pathStyle = b }
        self.init(
            name: name,
            endpoint: settings.endpoint,
            region: settings.region,
            bucket: settings.bucket,
            prefix: settings.normalizedPrefix,
            pathStyle: pathStyle,
            accessKeyId: settings.accessKey,
            secretAccessKey: secretKey,
            vaultPassword: password
        )
    }

    /// S3 settings for the Add Vault form.
    public var settings: VaultSettings {
        var s = VaultSettings(
            storageMode: .s3,
            endpoint: endpoint.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines),
            bucket: bucket.trimmingCharacters(in: .whitespacesAndNewlines),
            prefix: prefix.trimmingCharacters(in: .whitespacesAndNewlines),
            accessKey: accessKeyId.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        if !pathStyle { s.extraFields["pathStyle"] = .bool(false) }
        return s
    }

    /// Name for the new vault: the shared name made valid, with " 2", " 3"… when taken.
    /// Falls back to the bucket-based suggestion when the shared name is empty.
    public func importName(others: [String]) -> String {
        var base = String(VaultDisplayName.normalize(name).map { VaultDisplayName.isAllowed($0) ? $0 : "-" })
        while base.hasPrefix(".") { base.removeFirst() }
        base = String(base.prefix(VaultDisplayName.maxLength)).trimmingCharacters(in: .whitespaces)
        if base.replacingOccurrences(of: ".", with: "").isEmpty {
            return VaultDisplayName.suggested(for: settings, others: others)
        }
        return VaultDisplayName.uniquified(base, others: others)
    }

    /// Things to tell the person before they add the vault (not errors).
    public var importNotes: [String] {
        var notes: [String] = []
        let missing = [("access key ID", accessKeyId), ("secret access key", secretAccessKey), ("vault password", vaultPassword)]
            .filter { $0.1.isEmpty }.map(\.0)
        if !missing.isEmpty {
            notes.append("The code doesn't include the \(missing.joined(separator: ", ")). Enter it below.")
        }
        if !pathStyle {
            notes.append("The shared vault uses virtual-hosted addressing; CryptoMako for iPhone and iPad always uses path-style requests. Most S3 services accept both.")
        }
        if let scheme = URL(string: endpoint.trimmingCharacters(in: .whitespaces))?.scheme?.lowercased(), scheme != "https" {
            notes.append("The endpoint doesn't use https://. iPhone and iPad only connect to S3 over HTTPS, so this vault won't open here until the endpoint does.")
        }
        return notes
    }
}
