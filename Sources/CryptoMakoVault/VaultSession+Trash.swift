import CryptoMakoShared
import Foundation

// MARK: - Vault Trash (same rules as CryptoMako for Mac, moveToVaultTrash)

extension ConflictName {
    /// "name 2.ext", "name 3.ext"… for a free name in a folder (same rule as Mac ConflictName.numbered).
    public static func numbered(_ original: String, _ n: Int) -> String {
        let (base, ext) = split(original)
        return "\(base) \(n)\(ext)"
    }

    /// Splits "report.final.pdf" into ("report.final", ".pdf"); ".bashrc" and "README" have no extension.
    static func split(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = String(name[dot...])
        if ext.count == 1 { return (name, "") }
        return (String(name[..<dot]), ext)
    }
}

/// What a Delete does to an item.
public enum TrashOutcome: Equatable, Sendable {
    /// Moved into "CryptoMako Trash"; the returned node is the item there.
    case movedToTrash
    /// Removed from the bucket (item already in the trash, or the trash folder itself).
    case deletedPermanently
}

extension VaultSession {
    /// Folder at the vault root that Delete uses instead of deleting from the bucket.
    public static let trashFolderName = "CryptoMako Trash"

    /// The dirId of the root "CryptoMako Trash" folder, or nil if it doesn't exist.
    /// A file with that name doesn't count.
    public func vaultTrashId() async throws -> String? {
        try await list(dirId: "").first { $0.kind == .directory && $0.cleartextName == Self.trashFolderName }?.dirId
    }

    /// True when `node` is the trash folder or anywhere inside it (any depth).
    public func isInVaultTrash(_ node: VaultNode, trashId: String? = nil) async throws -> Bool {
        let id: String?
        if let trashId { id = trashId } else { id = try await vaultTrashId() }
        guard let trash = id else { return false }
        if node.kind == .directory, node.dirId == trash { return true }
        var current = node.parentDirId
        var hops = 0
        while !current.isEmpty, hops < 256 {
            if current == trash { return true }
            // Walk up: find which folder holds `current`, from the root down.
            guard let parent = try await parentOfDirectory(current) else { return false }
            current = parent
            hops += 1
        }
        return false
    }

    /// Parent dirId of a folder, found by a depth-first walk from the vault root.
    func parentOfDirectory(_ dirId: String) async throws -> String? {
        var stack = [""]
        var seen: Set<String> = [""]
        while let dir = stack.popLast() {
            for child in try await list(dirId: dir) where child.kind == .directory {
                guard let id = child.dirId, seen.insert(id).inserted else { continue }
                if id == dirId { return dir }
                stack.append(id)
            }
        }
        return nil
    }

    /// "Move to Trash": moves the item into the "CryptoMako Trash" folder at the vault
    /// root instead of deleting it from the bucket. A plain move through `moveNode`:
    /// file contents aren't touched, and a folder moves by rewriting its dir.c9r with
    /// the same folder ID. Name clashes in the trash become "name 2.ext", "name 3.ext"…
    /// The trash folder is created the first time something is trashed.
    /// Items already in the trash, and the trash folder itself, are left alone.
    @discardableResult
    public func moveToVaultTrash(_ node: VaultNode) async throws -> VaultNode {
        let trashId: String
        if let id = try await vaultTrashId() {
            trashId = id
        } else {
            do {
                let created = try await createDirectory(parentDirId: "", cleartextName: Self.trashFolderName)
                guard let id = created.dirId else { throw VaultError.notADirectory(Self.trashFolderName) }
                trashId = id
            } catch VaultError.alreadyExists {
                // Another device created it at the same moment: use theirs.
                guard let id = try await vaultTrashId() else { throw VaultError.alreadyExists(Self.trashFolderName) }
                trashId = id
            }
        }
        if try await isInVaultTrash(node, trashId: trashId) { return node }
        let taken = Set(try await list(dirId: trashId).map(\.cleartextName))
        var name = node.cleartextName
        var n = 2
        while taken.contains(name) {
            name = ConflictName.numbered(node.cleartextName, n)
            n += 1
        }
        return try await moveNode(node, toParentDirId: trashId, newName: name)
    }

    /// Delete as the user means it: move to "CryptoMako Trash", unless the item is
    /// already in the trash or is the trash folder, in which case it is deleted from
    /// the bucket (folders recursively). Never empties the trash automatically.
    @discardableResult
    public func trashOrDelete(_ node: VaultNode, onProgress: (@Sendable () -> Void)? = nil) async throws -> TrashOutcome {
        if try await isInVaultTrash(node) {
            try await deleteNode(node, recursive: true, onProgress: onProgress)
            return .deletedPermanently
        }
        try await moveToVaultTrash(node)
        onProgress?()
        return .movedToTrash
    }

    /// "Empty Trash": permanently deletes everything inside "CryptoMako Trash" and keeps
    /// the (now empty) folder. Returns how many items were deleted.
    @discardableResult
    public func emptyVaultTrash(onProgress: (@Sendable () -> Void)? = nil) async throws -> Int {
        guard let trashId = try await vaultTrashId() else { return 0 }
        let items = try await list(dirId: trashId)
        for item in items {
            try await deleteNode(item, recursive: true, onProgress: onProgress)
        }
        return items.count
    }
}
