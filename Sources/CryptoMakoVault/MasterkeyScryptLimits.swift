import Foundation

/// Upper/lower bounds for the scrypt parameters read from `masterkey.cryptomator`.
///
/// The masterkey file is attacker-controllable (it lives on the S3 bucket), and
/// cryptolib-swift feeds `scryptCostParam` / `scryptBlockSize` straight into
/// scrypt. Without a cap a tampered file can force a multi-GB allocation (and a
/// jetsam kill) at unlock. Limits match desktop CryptoMako exactly so a vault
/// that opens on one platform opens on all of them:
/// N is a power of two with 2 <= N <= 2^20, and 1 <= r <= 16.
public enum MasterkeyScryptLimits {
    public static let minCostParam = 2
    public static let maxCostParam = 1 << 20 // 1_048_576
    public static let minBlockSize = 1
    public static let maxBlockSize = 16

    private struct Params: Decodable {
        let scryptCostParam: Int?
        let scryptBlockSize: Int?
    }

    public static func isAllowed(costParam: Int, blockSize: Int) -> Bool {
        guard costParam >= minCostParam, costParam <= maxCostParam,
              costParam & (costParam - 1) == 0
        else { return false }
        return blockSize >= minBlockSize && blockSize <= maxBlockSize
    }

    /// Fail closed on anything outside the limits. Must run before cryptolib's
    /// `MasterkeyFile.unlock` (i.e. before any scrypt work).
    public static func validate(masterkeyFileData data: Data) throws {
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw VaultError.unlockFailed
        }
        let params: Params
        do {
            params = try JSONDecoder().decode(Params.self, from: data)
        } catch {
            // Present but not an integer (string, float, bool, overflow).
            throw VaultError.unsupportedScryptParameters(costParam: nil, blockSize: nil)
        }
        guard let n = params.scryptCostParam, let r = params.scryptBlockSize,
              isAllowed(costParam: n, blockSize: r)
        else {
            throw VaultError.unsupportedScryptParameters(costParam: params.scryptCostParam, blockSize: params.scryptBlockSize)
        }
    }
}
