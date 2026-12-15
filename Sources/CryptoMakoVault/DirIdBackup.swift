import CryptomatorCryptoLib
import Foundation

/// dirid.c9r, the directory-id backup (Cryptomator docs "vault.mdx" / cryptofs
/// DirectoryIdBackup): optional and recovery-only. The folder's own dir ID as ASCII,
/// encrypted like any file content (file header + content encryption). The root ID is
/// "", so the root's dirid.c9r is an encrypted empty file. dir.c9r stays plaintext.
///
/// Agreed CryptoMako rule: writers always encrypt; readers accept encrypted
/// (>= 68 bytes and decrypts to <= 36 ASCII chars), plaintext (<= 36 ASCII chars, older
/// CryptoMako subfolders) and empty (older roots). Listings never read it and nothing
/// repairs old plaintext files automatically.
public enum DirIdBackup {
    /// Longest ID a reader accepts (a UUID string), as in cryptofs.
    public static let maxIdLength = 36
    /// Size of the format 8 file header; an encrypted backup is never shorter.
    public static let minEncryptedSize = 68

    public enum Form: Equatable, Sendable {
        /// Empty file (older CryptoMako root folders).
        case empty
        /// The id as plaintext ASCII (CryptoMako subfolders before build 107).
        case plaintext(String)
        /// Encrypted per spec (what every writer produces now).
        case encrypted(String)
        /// Present but none of the accepted forms (corrupt, too long, wrong key).
        case unreadable
        case missing
    }

    /// Encrypted dirid.c9r bytes for dirId (root: "").
    public static func encrypt(dirId: String, cryptor: Cryptor) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cryptomako-dirid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let clear = tmp.appendingPathComponent("dirid")
        let cipher = tmp.appendingPathComponent("dirid.c9r")
        try Data(dirId.utf8).write(to: clear)
        try cryptor.encryptContent(from: clear, to: cipher)
        return try Data(contentsOf: cipher)
    }

    /// Classifies stored dirid.c9r bytes.
    public static func read(_ data: Data, cryptor: Cryptor) -> Form {
        if data.isEmpty { return .empty }
        if data.count >= minEncryptedSize, let id = try? decrypt(data, cryptor: cryptor) {
            return isValidId(id) ? .encrypted(String(decoding: id, as: UTF8.self)) : .unreadable
        }
        if data.count <= maxIdLength, isValidId(data) {
            return .plaintext(String(decoding: data, as: UTF8.self))
        }
        return .unreadable
    }

    private static func isValidId(_ bytes: Data) -> Bool {
        bytes.count <= maxIdLength && bytes.allSatisfy { $0 >= 0x20 && $0 < 0x7F }
    }

    private static func decrypt(_ data: Data, cryptor: Cryptor) throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cryptomako-dirid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cipher = tmp.appendingPathComponent("dirid.c9r")
        let clear = tmp.appendingPathComponent("dirid")
        try data.write(to: cipher)
        try cryptor.decryptContent(from: cipher, to: clear)
        return try Data(contentsOf: clear)
    }
}
