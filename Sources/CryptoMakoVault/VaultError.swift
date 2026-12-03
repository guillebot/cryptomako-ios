import Foundation
import CryptoMakoS3

public enum VaultError: Error, LocalizedError {
    case unlockFailed
    case unsupportedFormat(Int)
    case unsupportedCipherCombo(String)
    case missingVaultConfig
    case missingMasterkey
    /// `masterkey.cryptomator` scrypt N/r outside the cross-platform CryptoMako
    /// limits (N power of two in 2...2^20, r in 1...16). Raised before any scrypt work.
    case unsupportedScryptParameters(costParam: Int?, blockSize: Int?)
    case invalidJWT
    case pathNotFound(String)
    case notAFile(String)
    case notADirectory(String)
    case invalidPath(String)
    case alreadyExists(String)
    case directoryNotEmpty(String)
    case store(ObjectStoreError)

    public var errorDescription: String? {
        switch self {
        case .unlockFailed:
            return "unlock failed"
        case .unsupportedFormat(let format):
            return "unsupported vault format \(format)"
        case .unsupportedCipherCombo(let combo):
            return "unsupported cipherCombo \(combo)"
        case .missingVaultConfig:
            return "vault.cryptomator is missing"
        case .missingMasterkey:
            return "masterkey.cryptomator is missing"
        case .unsupportedScryptParameters(let costParam, let blockSize):
            let n = costParam.map(String.init) ?? "missing"
            let r = blockSize.map(String.init) ?? "missing"
            return "masterkey.cryptomator scrypt parameters not supported (N=\(n), r=\(r)); "
                + "N must be a power of two between 2 and \(MasterkeyScryptLimits.maxCostParam), "
                + "r between \(MasterkeyScryptLimits.minBlockSize) and \(MasterkeyScryptLimits.maxBlockSize)"
        case .invalidJWT:
            return "unlock failed"
        case .pathNotFound(let path):
            return "path not found: \(path)"
        case .notAFile(let path):
            return "not a file: \(path)"
        case .notADirectory(let path):
            return "not a directory: \(path)"
        case .invalidPath(let path):
            return "invalid path: \(path)"
        case .alreadyExists(let path):
            return "already exists: \(path)"
        case .directoryNotEmpty(let path):
            return "directory not empty: \(path)"
        case .store(let error):
            return error.localizedDescription
        }
    }
}
