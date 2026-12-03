import Foundation

/// Single validator for vault entry names, both decrypted (listing: invalid
/// entries are skipped) and user-supplied (writes: invalid names throw).
///
/// Matches desktop CryptoMako: rejects empty, `.`, `..`, `/`, NUL and every
/// control character (U+0000–U+001F, U+007F–U+009F). Windows-only reserved
/// characters are intentionally not rejected on iOS.
public enum VaultNameValidator {
    public static func isValid(_ name: String) -> Bool {
        if name.isEmpty || name == "." || name == ".." {
            return false
        }
        for scalar in name.unicodeScalars {
            let v = scalar.value
            if v == 0x2F { return false }               // '/'
            if v <= 0x1F { return false }               // C0 controls incl. NUL
            if (0x7F...0x9F).contains(v) { return false } // DEL + C1 controls
        }
        return true
    }

    /// Throws `VaultError.invalidPath` for a user-supplied name that is not valid.
    public static func validate(_ name: String) throws {
        guard isValid(name) else {
            throw VaultError.invalidPath(name)
        }
    }
}
