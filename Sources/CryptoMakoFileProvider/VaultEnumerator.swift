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
                let tracking = try await index.tracking(fresh: false)
                await index.invalidateListing()
                let nodes = try await index.changes.enumerateItems(
                    dirId: dirId, identity: tracking.identity, epoch: tracking.epoch,
                    lister: { [index] in try await index.children(of: $0) }
                )
                log.info?.info("enumerate dirId=\(self.dirId, privacy: .public) count=\(nodes.count)")
                observer.didEnumerate(VaultListingItems.items(nodes: nodes, dirId: dirId, containerIdentifier: containerIdentifier))
                observer.finishEnumerating(upTo: nil)
            } catch {
                log.error?.error("enumerate failed dirId=\(self.dirId, privacy: .public): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    /// S3 has no change feed: re-list and diff against the persisted snapshot of what
    /// the system was last told. When that's impossible (old/foreign anchor, vault
    /// replaced, new unlock, no snapshot) the anchor expires and the system re-enumerates,
    /// never "no changes" from a stale anchor.
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        task = Task {
            do {
                let tracking = try await index.tracking(fresh: true)
                await index.invalidateListing()
                let result = try await index.changes.enumerateChanges(
                    dirId: dirId, from: anchor.rawValue, identity: tracking.identity, epoch: tracking.epoch,
                    lister: { [index] in try await index.children(of: $0) }
                )
                switch result {
                case .expired(let reason):
                    log.info?.info("enumerateChanges dirId=\(self.dirId, privacy: .public): anchor expired (\(reason, privacy: .public))")
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                case .changes(let nodes, let deletedIds, let next):
                    let updated = VaultListingItems.items(nodes: nodes, dirId: dirId, containerIdentifier: containerIdentifier)
                    var deleted = Set(deletedIds).union(await index.takeRetired())
                    deleted.subtract(updated.map(\.itemIdentifier.rawValue))
                    if !deleted.isEmpty {
                        observer.didDeleteItems(withIdentifiers: deleted.sorted().map { NSFileProviderItemIdentifier(rawValue: $0) })
                    }
                    if !updated.isEmpty { observer.didUpdate(updated) }
                    observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(next.data), moreComing: false)
                }
            } catch {
                log.error?.error(
                    "enumerateChanges failed dirId=\(self.dirId, privacy: .public): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)"
                )
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    /// nil (no anchor yet) until this process has seen the vault; never a timestamp
    /// that would make any old anchor look current.
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            completionHandler(await index.cachedAnchor().map { NSFileProviderSyncAnchor($0.data) })
        }
    }
}

/// Working set: every folder the system has listed (persisted across extension
/// relaunches) plus the root, diffed against the stored snapshots, so files another
/// device added, deleted or renamed show up after signalEnumerator(.workingSet).
final class WorkingSetEnumerator: NSObject, NSFileProviderEnumerator {
    private let index: VaultIndex
    private var task: Task<Void, Never>?

    init(index: VaultIndex) { self.index = index }

    func invalidate() {
        task?.cancel()
        task = nil
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        task = Task {
            do {
                let tracking = try await index.tracking(fresh: true)
                await index.invalidateListing()
                let nodes = try await index.changes.enumerateWorkingSetItems(
                    identity: tracking.identity, epoch: tracking.epoch,
                    lister: { [index] in try await index.children(of: $0) }
                )
                observer.didEnumerate(await items(for: nodes))
                observer.finishEnumerating(upTo: nil)
            } catch {
                log.error?.error("working set enumerate failed: \(logErrorCode(error), privacy: .public)")
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        task = Task {
            do {
                let tracking = try await index.tracking(fresh: true)
                await index.invalidateListing()
                let result = try await index.changes.enumerateWorkingSet(
                    from: anchor.rawValue, identity: tracking.identity, epoch: tracking.epoch,
                    lister: { [index] in try await index.children(of: $0) }
                )
                switch result {
                case .expired(let reason):
                    log.info?.info("working set: anchor expired (\(reason, privacy: .public))")
                    observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
                case .changes(let nodes, let deletedIds, let next):
                    let updated = await items(for: nodes)
                    var deleted = Set(deletedIds).union(await index.takeRetired())
                    deleted.subtract(updated.map(\.itemIdentifier.rawValue))
                    if !deleted.isEmpty {
                        observer.didDeleteItems(withIdentifiers: deleted.sorted().map { NSFileProviderItemIdentifier(rawValue: $0) })
                    }
                    if !updated.isEmpty { observer.didUpdate(updated) }
                    observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(next.data), moreComing: false)
                }
            } catch {
                log.error?.error("working set changes failed: \(logErrorCode(error), privacy: .public)")
                observer.finishEnumeratingWithError(error)
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task {
            completionHandler(await index.cachedAnchor().map { NSFileProviderSyncAnchor($0.data) })
        }
    }

    /// Items need their exact parent identifier; resolve each parent folder once.
    private func items(for nodes: [VaultNode]) async -> [NSFileProviderItem] {
        var result: [NSFileProviderItem] = []
        for (parent, children) in Dictionary(grouping: nodes, by: \.parentDirId) {
            let container: NSFileProviderItemIdentifier
            if parent.isEmpty {
                container = .rootContainer
            } else if let info = try? await index.directoryInfo(dirId: parent, hintParent: nil) {
                container = ItemID.directory(dirId: parent, parentDirId: info.parentDirId)
            } else {
                continue
            }
            result += VaultListingItems.items(nodes: children, dirId: parent, containerIdentifier: container)
        }
        return result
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
