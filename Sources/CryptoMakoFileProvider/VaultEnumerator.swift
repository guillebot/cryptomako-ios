import CryptoMakoVault
import FileProvider
import Foundation
import OSLog

/// Builds the File Provider items for one directory listing.
enum VaultListingItems {
    static func items(nodes: [VaultNode], dirId: String, containerIdentifier: NSFileProviderItemIdentifier) -> [NSFileProviderItem] {
        var items: [NSFileProviderItem] = []
        for node in nodes {
            switch node.kind {
            case .directory:
                guard let childId = node.dirId else { continue }
                items.append(VaultItem.directory(dirId: childId, parentDirId: dirId, name: node.cleartextName, parentItemIdentifier: containerIdentifier))
            case .file:
                items.append(VaultItem.file(node: node, parentItemIdentifier: containerIdentifier))
            case .symlink:
                continue
            }
        }
        return items
    }
}

final class VaultEnumerator: NSObject, NSFileProviderEnumerator {
    private let dirId: String
    /// Must be the **exact** itemIdentifier of this container so children's
    /// parentItemIdentifier matches (FPFS disconnects on mismatch, e.g. d:id vs d:/id).
    private let containerIdentifier: NSFileProviderItemIdentifier
    private let index: VaultIndex
    private var task: Task<Void, Never>?

    init(
        dirId: String,
        containerIdentifier: NSFileProviderItemIdentifier,
        index: VaultIndex
    ) {
        self.dirId = dirId
        self.containerIdentifier = containerIdentifier
        self.index = index
    }

    func invalidate() {
        task?.cancel()
        task = nil
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        task = Task {
            do {
                // Refresh listing from S3, but keep DirectoryIndex parent map via children().
                await index.invalidateListing()
                let nodes = try await index.children(of: dirId)
                log.info("enumerate dirId=\(self.dirId, privacy: .public) count=\(nodes.count)")
                let items = VaultListingItems.items(nodes: nodes, dirId: dirId, containerIdentifier: containerIdentifier)
                await index.recordSnapshot(dirId: dirId, identifiers: Set(items.map(\.itemIdentifier.rawValue)))
                observer.didEnumerate(items)
                observer.finishEnumerating(upTo: nil)
            } catch {
                log.error("enumerate failed dirId=\(self.dirId, privacy: .public): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        // Full refresh of children plus deletions (removed, renamed, moved away).
        task = Task {
            do {
                await index.invalidateListing()
                let nodes = try await index.children(of: dirId)
                let updated = VaultListingItems.items(nodes: nodes, dirId: dirId, containerIdentifier: containerIdentifier)
                let deleted = await index.takeDeletions(dirId: dirId, current: Set(updated.map(\.itemIdentifier.rawValue)))
                if !deleted.isEmpty {
                    observer.didDeleteItems(withIdentifiers: deleted.map { NSFileProviderItemIdentifier(rawValue: $0) })
                }
                if !updated.isEmpty {
                    observer.didUpdate(updated)
                }
                observer.finishEnumeratingChanges(upTo: VaultSyncAnchor.make(), moreComing: false)
            } catch {
                log.error(
                    "enumerateChanges failed dirId=\(self.dirId, privacy: .public): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)"
                )
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(VaultSyncAnchor.make())
    }
}

enum VaultSyncAnchor {
    static func make() -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(String(Date().timeIntervalSince1970).utf8))
    }
}

/// Working set: re-checks the folders the system has open in this process, so renames,
/// conflict copies and changes made by the app show up after signalEnumerator(.workingSet).
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let index: VaultIndex
    private var task: Task<Void, Never>?

    init(index: VaultIndex) { self.index = index }

    func invalidate() {
        task?.cancel()
        task = nil
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        task = Task {
            var deleted: [NSFileProviderItemIdentifier] = []
            var updated: [NSFileProviderItem] = []
            await index.invalidateListing()
            for dirId in await index.trackedDirectories() {
                guard let nodes = try? await index.children(of: dirId) else { continue }
                let container: NSFileProviderItemIdentifier
                if dirId.isEmpty {
                    container = .rootContainer
                } else if let info = try? await index.directoryInfo(dirId: dirId, hintParent: nil) {
                    container = ItemID.directory(dirId: dirId, parentDirId: info.parentDirId)
                } else {
                    continue
                }
                let items = VaultListingItems.items(nodes: nodes, dirId: dirId, containerIdentifier: container)
                updated += items
                deleted += await index.takeDeletions(dirId: dirId, current: Set(items.map(\.itemIdentifier.rawValue)))
                    .map { NSFileProviderItemIdentifier(rawValue: $0) }
            }
            if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
            if !updated.isEmpty { observer.didUpdate(updated) }
            observer.finishEnumeratingChanges(upTo: VaultSyncAnchor.make(), moreComing: false)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(VaultSyncAnchor.make())
    }
}

/// trashContainer must enumerate without throwing. We permanent-delete on Delete
/// (no soft trash inventory), so it stays empty.
final class EmptyVaultEnumerator: NSObject, NSFileProviderEnumerator {
    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        observer.finishEnumerating(upTo: nil)
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(NSFileProviderSyncAnchor(Data("empty".utf8)))
    }
}
