import Foundation

/// Encrypted-name spelling rules shared by every reader.
///
/// Cryptomator writes base64url names WITH '=' padding, and so does CryptoMako for iOS.
/// CryptoMako for Windows wrote them without padding for a while (e.g.
/// "3J-eFA2amSk9v6sUF8kqxP4w1T4v9LY.c9r"), and those vaults hold many such entries.
/// Readers re-pad before decoding; writers keep writing padded names; operations always
/// use the S3 key an entry was listed under, never a recomputed one.
public enum CipherNames {
    /// base64url text with exactly the '=' padding its length needs. Correctly padded
    /// names come back unchanged; lengths no valid base64 can have (n % 4 == 1) too.
    public static func padded(_ base64url: String) -> String {
        var stem = base64url
        while stem.hasSuffix("=") { stem.removeLast() }
        let remainder = stem.utf8.count % 4
        guard remainder == 2 || remainder == 3 else { return remainder == 0 ? stem : base64url }
        return stem + String(repeating: "=", count: 4 - remainder)
    }

    /// The encrypted name without '=' padding (and without the .c9r suffix), used to
    /// recognise two spellings of the same name.
    public static func unpaddedStem(_ cipherName: String) -> String {
        var stem = cipherName.hasSuffix(".c9r") ? String(cipherName.dropLast(4)) : cipherName
        while stem.hasSuffix("=") { stem.removeLast() }
        return stem
    }

    /// True when the stored name is in canonical (padded) form.
    public static func isCanonical(_ cipherName: String) -> Bool {
        guard cipherName.hasSuffix(".c9r") else { return true } // .c9s: hash, no padding question
        let stem = String(cipherName.dropLast(4))
        return padded(stem) == stem
    }

    /// One node per (cleartext name, kind) in a folder. When a padded and an unpadded
    /// entry decode to the same name, the padded one (what CryptoMako writes, so the
    /// newer copy after an edit from iOS/macOS) is shown; each kept node still carries
    /// its own stored key. Order of first appearance is preserved.
    public static func collapsingDuplicates(_ nodes: [VaultNode]) -> [VaultNode] {
        var chosen: [String: Int] = [:]
        var result: [VaultNode] = []
        for node in nodes {
            let key = (node.kind == .directory ? "d:" : "f:") + node.cleartextName
            if let index = chosen[key] {
                if !isCanonical(result[index].cipherName) && isCanonical(node.cipherName) {
                    result[index] = node
                }
            } else {
                chosen[key] = result.count
                result.append(node)
            }
        }
        return result
    }
}
