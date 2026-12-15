import CryptomatorCryptoLib
import CryptoMakoS3
import CryptoMakoShared
import Foundation

// MARK: - Conflict copies

/// Cross-platform conflict-copy name: "name (Conflict from <device> YYYY-MM-DD HHmm).ext",
/// local time, device display name with "/" and ":" removed.
public enum ConflictName {
    public static func sanitizeDevice(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "another device" : cleaned
    }

    public static func stamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HHmm"
        return f.string(from: date)
    }

    /// attempt 1 is the plain conflict name; 2, 3… add a counter inside the parentheses.
    public static func make(for name: String, device: String, date: Date, timeZone: TimeZone = .current, attempt: Int = 1) -> String {
        let ns = name as NSString
        let ext = ns.pathExtension
        let hasExt = !ext.isEmpty
        let base = hasExt ? ns.deletingPathExtension : name
        let counter = attempt > 1 ? " \(attempt)" : ""
        let tag = " (Conflict from \(sanitizeDevice(device)) \(stamp(date, timeZone: timeZone))\(counter))"
        return base + tag + (hasExt ? "." + ext : "")
    }
}

extension VaultSession {
    /// Saves contents under a fresh conflict-copy name next to the original, never
    /// overwriting anything (If-None-Match on every try).
    public func saveConflictCopy(
        parentDirId: String,
        originalName: String,
        contentsURL: URL,
        device: String,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) async throws -> VaultNode {
        var lastError: Error = VaultError.alreadyExists(originalName)
        for attempt in 1...20 {
            let name = ConflictName.make(for: originalName, device: device, date: date, timeZone: timeZone, attempt: attempt)
            do {
                return try await createOrOverwriteFile(
                    parentDirId: parentDirId,
                    cleartextName: name,
                    contentsURL: contentsURL,
                    condition: .ifNoneMatch
                )
            } catch ObjectStoreError.preconditionFailed {
                lastError = VaultError.alreadyExists(name)
                continue
            }
        }
        throw lastError
    }
}

// MARK: - Rename / move

extension VaultSession {
    struct TargetKeys {
        let encName: String
        let displayCipherName: String
        let shortened: Bool
        /// Folder for shortened names ("…/xyz.c9s/"), or nil.
        let shortFolder: String?
        let parentPrefix: String
    }

    func targetKeys(parentDirId: String, cleartextName: String) throws -> TargetKeys {
        try withCryptor {
            let encName = try cryptor.encryptFileName(cleartextName, dirId: Data(parentDirId.utf8)) + ".c9r"
            let parentPrefix = try DirLayout.ciphertextDirectoryPrefix(prefix: location.prefix, cryptor: cryptor, dirId: parentDirId)
            let shortened = encName.count > config.shorteningThreshold
            let display = shortened ? DirLayout.shortenedName(ciphertextFileName: encName) : encName
            return TargetKeys(
                encName: encName,
                displayCipherName: display,
                shortened: shortened,
                shortFolder: shortened ? parentPrefix + display + "/" : nil,
                parentPrefix: parentPrefix
            )
        }
    }

    /// Another node in parentDirId already using this name (case-insensitive, since
    /// Files on iOS treats names that way), ignoring excluding (a case-only rename).
    public func nameTaken(_ name: String, in parentDirId: String, excluding: VaultNode? = nil) async throws -> VaultNode? {
        try await list(dirId: parentDirId).first { other in
            other.cleartextName.compare(name, options: [.caseInsensitive]) == .orderedSame
                && !(excluding.map { $0.parentDirId == other.parentDirId && $0.cipherName == other.cipherName } ?? false)
        }
    }

    /// True when candidate is root itself or any folder below it (depth-first listing of
    /// subfolders; only runs for folder moves to another parent).
    func isSameOrDescendant(_ candidate: String, of root: String) async throws -> Bool {
        if candidate == root { return true }
        var stack = [root]
        var seen: Set<String> = [root]
        while let dirId = stack.popLast() {
            for child in try await list(dirId: dirId) where child.kind == .directory {
                guard let id = child.dirId, seen.insert(id).inserted else { continue }
                if id == candidate { return true }
                stack.append(id)
            }
        }
        return false
    }

    /// name, or "name 2.ext", "name 3.ext"… until nothing in the folder uses it.
    public func availableName(_ name: String, in parentDirId: String) async throws -> String {
        let taken = Set(try await list(dirId: parentDirId).map { $0.cleartextName.lowercased() })
        if !taken.contains(name.lowercased()) { return name }
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        for n in 2...9_999 {
            let candidate = base + " \(n)" + (ext.isEmpty ? "" : "." + ext)
            if !taken.contains(candidate.lowercased()) { return candidate }
        }
        throw VaultError.alreadyExists(name)
    }

    /// Renames and/or moves a file or folder.
    /// Files: the ciphertext is copied to its new encrypted name (format 8 content does
    /// not depend on the name or folder), then the old object is deleted.
    /// Folders: only the folder's own dir.c9r (and name.c9s when shortened) moves; its
    /// contents stay under the unchanged directory id.
    /// Throws VaultError.alreadyExists when the target name is taken; never overwrites.
    public func moveNode(_ node: VaultNode, toParentDirId newParent: String, newName rawName: String) async throws -> VaultNode {
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard VaultNameValidator.isValid(newName) else { throw VaultError.invalidPath(rawName) }
        if newParent == node.parentDirId && newName == node.cleartextName { return node }
        if try await nameTaken(newName, in: newParent, excluding: node) != nil {
            throw VaultError.alreadyExists(newName)
        }
        if node.kind == .directory, let dirId = node.dirId, newParent != node.parentDirId,
           try await isSameOrDescendant(newParent, of: dirId) {
            throw VaultError.moveIntoItself(node.cleartextName)
        }
        let target = try targetKeys(parentDirId: newParent, cleartextName: newName)
        var written: [String] = []
        let newKey: String
        var eTag: String?
        do {
            switch node.kind {
            case .file, .symlink:
                newKey = target.shortFolder.map { $0 + "contents.c9r" } ?? target.parentPrefix + target.encName
                try await store.copyObject(from: node.ciphertextKey, to: newKey, condition: .ifNoneMatch)
                written.append(newKey)
                if let folder = target.shortFolder {
                    try await store.putObject(key: folder + "name.c9s", data: Data(target.encName.utf8))
                    written.append(folder + "name.c9s")
                }
                eTag = try? await store.headObject(key: newKey).eTag
            case .directory:
                guard let dirId = node.dirId else { throw VaultError.notADirectory(node.cleartextName) }
                if let folder = target.shortFolder {
                    _ = try await store.putObject(key: folder + "name.c9s", data: Data(target.encName.utf8), condition: .ifNoneMatch)
                    written.append(folder + "name.c9s")
                }
                newKey = (target.shortFolder ?? target.parentPrefix + target.encName + "/") + "dir.c9r"
                _ = try await store.putObject(key: newKey, data: Data(dirId.utf8), condition: .ifNoneMatch)
                written.append(newKey)
            }
        } catch {
            for key in written.reversed() { try? await store.deleteObject(key: key) }
            if case ObjectStoreError.preconditionFailed = error { throw VaultError.alreadyExists(newName) }
            throw error
        }

        // Remove the old entry. If that fails, undo the new one so there is never a duplicate.
        do {
            try await removeEntry(node)
        } catch {
            for key in written.reversed() { try? await store.deleteObject(key: key) }
            throw error
        }
        TransferMetrics.recordDeleteSuccess()
        return VaultNode(
            cleartextName: newName,
            kind: node.kind,
            cipherName: target.displayCipherName,
            parentDirId: newParent,
            dirId: node.dirId,
            ciphertextKey: newKey,
            size: node.size,
            eTag: eTag ?? node.eTag
        )
    }

    /// Deletes only the entry objects of a node (file ciphertext, or a folder's dir.c9r),
    /// plus name.c9s for shortened names. A folder's contents are untouched.
    func removeEntry(_ node: VaultNode) async throws {
        try await store.deleteObject(key: node.ciphertextKey)
        if node.cipherName.hasSuffix(".c9s"), let slash = node.ciphertextKey.lastIndex(of: "/") {
            let folder = String(node.ciphertextKey[...slash])
            try? await store.deleteObject(key: folder + "name.c9s")
        }
    }
}

// MARK: - dirid.c9r (directory-id backup)

extension VaultSession {
    public enum DirIdBackupForm: Equatable, Sendable {
        /// Empty file (older CryptoMako root folders).
        case empty
        /// The id as plaintext UTF-8 (CryptoMako subfolders so far).
        case plaintext(String)
        /// Encrypted like stock Cryptomator (content-encrypted id).
        case encrypted(String)
        case missing
    }

    /// Reads a folder's dirid.c9r in any of the forms CryptoMako platforms and stock
    /// Cryptomator write. Normal browsing never needs it; this is for checks and recovery.
    public func directoryIdBackup(forDirId dirId: String) async throws -> DirIdBackupForm {
        let prefix = try withCryptor {
            try DirLayout.ciphertextDirectoryPrefix(prefix: location.prefix, cryptor: cryptor, dirId: dirId)
        }
        let data: Data
        do {
            data = try await store.getObject(key: prefix + "dirid.c9r")
        } catch ObjectStoreError.notFound {
            return .missing
        }
        if data.isEmpty { return .empty }
        // A content-encrypted file is at least a 68-byte header; a bare id is shorter.
        if data.count < 68, let text = String(data: data, encoding: .utf8) {
            return .plaintext(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cryptomako-dirid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cipher = tmp.appendingPathComponent("dirid.c9r")
        let clear = tmp.appendingPathComponent("dirid")
        try data.write(to: cipher)
        try withCryptor { try cryptor.decryptContent(from: cipher, to: clear) }
        return .encrypted(String(decoding: try Data(contentsOf: clear), as: UTF8.self))
    }
}


// MARK: - Sizes

/// Format 8 content layout: 68-byte header, then 32 KiB cleartext chunks that each
/// carry 28 bytes of overhead (12-byte nonce + 16-byte GCM tag).
public enum VaultContentSize {
    public static let headerSize: Int64 = 68
    public static let chunkCleartext: Int64 = 32 * 1024
    public static let chunkOverhead: Int64 = 28

    public static func cleartext(fromCiphertext size: Int64) -> Int64 {
        guard size > headerSize else { return 0 }
        let body = size - headerSize
        let full = chunkCleartext + chunkOverhead
        let chunks = (body + full - 1) / full
        return body - chunks * chunkOverhead
    }
}
