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
    /// A folder can't be moved into itself or one of its subfolders.
    case moveIntoItself(String)
    case store(ObjectStoreError)

    public var errorDescription: String? {
        switch self {
        case .unlockFailed:
            return "Couldn't unlock the vault. Check the password."
        case .unsupportedFormat(let format):
            return "This vault uses format \(format); CryptoMako supports Cryptomator vault format 8."
        case .unsupportedCipherCombo(let combo):
            return "This vault uses the \(combo) cipher, which CryptoMako doesn't support."
        case .missingVaultConfig:
            return "No vault here: vault.cryptomator is missing. Check the bucket and prefix."
        case .missingMasterkey:
            return "The vault's key file (masterkey.cryptomator) is missing."
        case .unsupportedScryptParameters(let costParam, let blockSize):
            let n = costParam.map(String.init) ?? "missing"
            let r = blockSize.map(String.init) ?? "missing"
            return "masterkey.cryptomator scrypt parameters not supported (N=\(n), r=\(r)); "
                + "N must be a power of two between 2 and \(MasterkeyScryptLimits.maxCostParam), "
                + "r between \(MasterkeyScryptLimits.minBlockSize) and \(MasterkeyScryptLimits.maxBlockSize)"
        case .invalidJWT:
            return "Couldn't unlock the vault. Check the password."
        case .pathNotFound(let path):
            return "“\(path)” wasn't found in the vault."
        case .notAFile(let path):
            return "“\(path)” is a folder, not a file."
        case .notADirectory(let path):
            return "“\(path)” is a file, not a folder."
        case .invalidPath(let path):
            return "“\(path)” isn't a valid name."
        case .alreadyExists(let path):
            return "An item named “\(path)” already exists here."
        case .directoryNotEmpty(let path):
            return "The folder “\(path)” isn't empty."
        case .moveIntoItself(let path):
            return "The folder “\(path)” can't be moved into itself."
        case .store(let error):
            return error.localizedDescription
        }
    }
}
