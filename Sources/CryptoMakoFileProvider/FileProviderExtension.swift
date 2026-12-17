import CryptoMakoVault
import CryptoMakoShared
import FileProvider
import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
import CryptoMakoS3

/// Replicated File Provider over a Cryptomator format-8 vault on **remote** S3.
///
/// Decryption happens here, in-process. Finder never sees ciphertext.
///
/// **Remote-only writes:** `createItem` / `modifyItem` / `deleteItem` report success
/// only after `ObjectStore.putObject` / `deleteObject` succeeds on MinIO/S3.
/// Returning success without a remote put previously allowed rclone to fill
/// `~/Library/CloudStorage/CryptoMako-CryptoMako` with ~74GB of local-only
/// `backupsfotosfamilia` while the S3 vault still had only fixtures — that must
/// never happen again.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let index: VaultIndex

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        self.index = VaultIndex(domainIdentifier: domain.identifier.rawValue)
        super.init()
    }

    /// Tests: serve a domain from an injected index (fake unlock, scratch snapshots).
    init(domain: NSFileProviderDomain, index: VaultIndex) {
        self.domain = domain
        self.index = index
        super.init()
    }

    func invalidate() {
        Task { await index.invalidate() }
    }

    // MARK: - Reads

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        run { [domain, index] in
            // System containers are not vault nodes; returning noSuchItem here
            // breaks trash / working-set bookkeeping and contributes to Finder -36.
            if identifier == .trashContainer {
                completionHandler(VaultItem.trashContainerItem(), nil)
                return
            }
            if identifier == .workingSet {
                completionHandler(VaultItem.workingSetItem(), nil)
                return
            }
            guard let parsed = ItemID.parse(identifier) else {
                throw NSFileProviderError(.noSuchItem)
            }
            switch parsed {
            case .root:
                completionHandler(VaultItem.root(displayName: domain.displayName), nil)
            case .directory(let dirId, let knownParent):
                let info = try await index.directoryInfo(dirId: dirId, hintParent: knownParent)
                guard let info else {
                    throw NSFileProviderError(.noSuchItem)
                }
                // Use full d:<grandparent>/<parent> when known — `d:/<parent>` alone
                // desyncs FPFS and yields parentItemNotYetPropagated / Finder -36.
                let parentItem = try await Self.fullDirectoryIdentifier(
                    dirId: info.parentDirId,
                    index: index
                )
                completionHandler(
                    VaultItem.directory(
                        dirId: dirId,
                        parentDirId: info.parentDirId,
                        name: info.name,
                        parentItemIdentifier: parentItem
                    ),
                    nil
                )
            case .file(let parentDirId, let cipherName):
                guard let node = try await index.file(parentDirId: parentDirId, cipherName: cipherName) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let parentItem = try await Self.fullDirectoryIdentifier(
                    dirId: parentDirId,
                    index: index
                )
                completionHandler(VaultItem.file(node: node, parentItemIdentifier: parentItem), nil)
            }
        } onError: { error in
            completionHandler(nil, error)
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        run { [index] in
            guard case .file(let parentDirId, let cipherName)? = ItemID.parse(itemIdentifier) else {
                throw NSFileProviderError(.noSuchItem)
            }
            guard let node = try await index.file(parentDirId: parentDirId, cipherName: cipherName) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let session = try await index.session()
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("cryptomako-\(UUID().uuidString)")
            try await session.fetch(node: node, to: destination)
            let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? (node.size ?? 0)
            TransferMetrics.recordDownload(bytes: size)
            completionHandler(destination, VaultItem.file(node: node), nil)
        } onError: { error in
            completionHandler(nil, nil, error)
        }
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        // Required system containers — must not throw (Finder Trash / FPFS sync).
        if containerItemIdentifier == .workingSet {
            return WorkingSetEnumerator(index: index)
        }
        if containerItemIdentifier == .trashContainer {
            return EmptyVaultEnumerator()
        }
        switch ItemID.parse(containerItemIdentifier) {
        case .root:
            return VaultEnumerator(
                dirId: "",
                containerIdentifier: .rootContainer,
                index: index
            )
        case .directory(let dirId, _):
            return VaultEnumerator(
                dirId: dirId,
                containerIdentifier: containerItemIdentifier,
                index: index
            )
        default:
            throw NSFileProviderError(.noSuchItem)
        }
    }

    // MARK: - Writes (remote commit required)

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let hintedSize: Int64 = {
            if let url,
               let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                return Int64(n)
            }
            return 1
        }()
        return runUpload(byteCount: max(hintedSize, 1), fileName: itemTemplate.filename, body: { [index, domain] progress in
            let session = try await index.session()
            let parentDirId = try Self.parentDirId(from: itemTemplate.parentItemIdentifier)
            let parentItem = itemTemplate.parentItemIdentifier
            let name = itemTemplate.filename
            let existing = try await session.nameTaken(name, in: parentDirId)

            if itemTemplate.contentType?.conforms(to: .folder) == true {
                if let existing {
                    // Re-import after a domain reset: the folder is already there.
                    if options.contains(.mayAlreadyExist), existing.kind == .directory, let dirId = existing.dirId {
                        completionHandler(VaultItem.directory(dirId: dirId, parentDirId: parentDirId, name: existing.cleartextName, parentItemIdentifier: parentItem), [], false, nil)
                        return
                    }
                    // Standard Files behavior: the system picks "name 2" and retries.
                    throw NSFileProviderError(.filenameCollision)
                }
                let node: VaultNode
                do {
                    node = try await session.createDirectory(parentDirId: parentDirId, cleartextName: name, skipExistsCheck: true)
                } catch VaultError.alreadyExists {
                    throw NSFileProviderError(.filenameCollision)
                }
                await index.invalidateListing()
                completionHandler(VaultItem.directory(dirId: node.dirId ?? "", parentDirId: parentDirId, name: name, parentItemIdentifier: parentItem), [], false, nil)
                return
            }

            // Zero-byte create when the system gives no contents.
            let source: URL
            var cleanup: URL?
            if let url {
                source = url
            } else {
                let empty = FileManager.default.temporaryDirectory.appendingPathComponent("cryptomako-empty-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: empty.path, contents: Data(), attributes: nil)
                source = empty
                cleanup = empty
            }
            defer { if let cleanup { try? FileManager.default.removeItem(at: cleanup) } }

            if let existing {
                guard options.contains(.mayAlreadyExist), existing.kind == .file else {
                    throw NSFileProviderError(.filenameCollision)
                }
                // Re-import: same size means same file; otherwise keep both.
                let localSize = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                if let cipher = existing.size, VaultContentSize.cleartext(fromCiphertext: cipher) == localSize {
                    completionHandler(VaultItem.file(node: existing, parentItemIdentifier: parentItem), [], false, nil)
                    return
                }
                let copy = try await session.saveConflictCopy(parentDirId: parentDirId, originalName: name, contentsURL: source, device: Self.deviceName())
                await index.invalidateListing()
                await Self.signalChanges(domain: domain)
                completionHandler(VaultItem.file(node: copy, parentItemIdentifier: parentItem), [], false, nil)
                return
            }

            let node: VaultNode
            do {
                node = try await session.createOrOverwriteFile(parentDirId: parentDirId, cleartextName: name, contentsURL: source, condition: .ifNoneMatch)
            } catch ObjectStoreError.preconditionFailed {
                // Another device created the same name first: keep theirs, save ours as a conflict copy.
                node = try await session.saveConflictCopy(parentDirId: parentDirId, originalName: name, contentsURL: source, device: Self.deviceName())
                await Self.signalChanges(domain: domain)
            }
            await index.invalidateListing()
            completionHandler(VaultItem.file(node: node, parentItemIdentifier: parentItem), [], false, nil)
            progress.completedUnitCount = progress.totalUnitCount
        }, onError: { error in
            // Fail closed: never report a local-only success.
            log.error?.error("createItem failed (no remote commit): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
            completionHandler(nil, [], false, error)
        })
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        log.info?.info(
            "modifyItem name=\(item.filename, privacy: .private) fields=\(String(describing: changedFields), privacy: .public) parent=\(item.parentItemIdentifier.rawValue, privacy: .public)"
        )
        // Even without .allowsTrashing, some paths reparent to the system trash.
        // Never delete from the bucket here: move the item into "CryptoMako Trash" in
        // the vault (items already in the trash stay there).
        if changedFields.contains(.parentItemIdentifier), Self.isTrashIdentifier(item.parentItemIdentifier) {
            log.info?.info("trash via modifyItem name=\(item.filename, privacy: .private) id=\(item.itemIdentifier.rawValue, privacy: .public)")
            return runLongDelete(label: "Moving \(item.filename) to CryptoMako Trash") { [index, domain] progress in
                let session = try await index.session()
                guard let parsed = ItemID.parse(item.itemIdentifier) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let node = try await Self.currentNode(parsed: parsed, session: session, index: index)
                let moved = try await session.moveToVaultTrash(node)
                progress.pulse()
                await index.invalidateListing()
                await index.retire(item.itemIdentifier.rawValue)
                await Self.signalChanges(domain: domain)
                let parent = item.parentItemIdentifier
                let result: VaultItem = moved.kind == .directory
                    ? .directory(dirId: moved.dirId ?? "", parentDirId: moved.parentDirId, name: moved.cleartextName, parentItemIdentifier: parent)
                    : .file(node: moved, parentItemIdentifier: parent)
                completionHandler(result.withIdentifier(item.itemIdentifier), [], false, nil)
            } onError: { error in
                log.error?.error("trash move failed: \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
                completionHandler(nil, [], false, error)
            }
        }

        let hintedSize: Int64 = {
            if let newContents,
               let n = try? newContents.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                return Int64(n)
            }
            return 1
        }()
        return runUpload(byteCount: max(hintedSize, 1), fileName: item.filename, body: { [index, domain] progress in
            let session = try await index.session()
            guard let parsed = ItemID.parse(item.itemIdentifier) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let wantsMove = changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier)
            let newParentDirId = try Self.parentDirId(from: item.parentItemIdentifier)
            let newName = item.filename
            let baseETag = Self.eTag(from: version)

            switch parsed {
            case .root:
                throw NSFileProviderError(.noSuchItem)

            case .directory(let dirId, let knownParent):
                let current = try await Self.resolveDirectory(dirId: dirId, knownParent: knownParent, session: session, index: index)
                guard wantsMove else {
                    completionHandler(item, [], false, nil)
                    return
                }
                if newParentDirId != current.parentDirId,
                   try await Self.isSameOrDescendant(newParentDirId, of: dirId, index: index) {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteInvalidFileNameError,
                                  userInfo: [NSLocalizedDescriptionKey: "A folder can't be moved into itself."])
                }
                let moved: VaultNode
                do {
                    moved = try await session.moveNode(current, toParentDirId: newParentDirId, newName: newName)
                } catch VaultError.alreadyExists {
                    throw NSFileProviderError(.filenameCollision)
                }
                await index.invalidateListing()
                let newItem = VaultItem.directory(dirId: dirId, parentDirId: newParentDirId, name: moved.cleartextName, parentItemIdentifier: item.parentItemIdentifier)
                if newItem.itemIdentifier != item.itemIdentifier {
                    // Moved folders get a new identifier; retire the old one so Files doesn't show both.
                    await index.retire(item.itemIdentifier.rawValue)
                    await Self.signalChanges(domain: domain)
                }
                completionHandler(newItem.withIdentifier(item.itemIdentifier), [], false, nil)

            case .file(let parentDirId, let cipherName):
                guard let current = try await index.file(parentDirId: parentDirId, cipherName: cipherName) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let contents = changedFields.contains(.contents) ? newContents : nil

                if let contents, !wantsMove {
                    // Overwrite only the version this edit was based on (If-Match).
                    let condition: WriteCondition = baseETag.map { .ifMatch($0) } ?? .none
                    do {
                        let node = try await session.createOrOverwriteFile(parentDirId: parentDirId, cleartextName: current.cleartextName, contentsURL: contents, condition: condition, replacing: current)
                        await index.invalidateListing()
                        completionHandler(VaultItem.file(node: node, parentItemIdentifier: item.parentItemIdentifier), [], false, nil)
                    } catch ObjectStoreError.preconditionFailed {
                        // Someone else changed it: never overwrite. Save ours next to it and
                        // hand the system the server's version, so both show up in Files.
                        _ = try await session.saveConflictCopy(parentDirId: parentDirId, originalName: current.cleartextName, contentsURL: contents, device: Self.deviceName())
                        await index.invalidateListing()
                        let remote = try await index.file(parentDirId: parentDirId, cipherName: cipherName) ?? current
                        await Self.signalChanges(domain: domain)
                        completionHandler(VaultItem.file(node: remote, parentItemIdentifier: item.parentItemIdentifier), [], false, nil)
                    }
                    return
                }

                guard wantsMove else {
                    completionHandler(item, [], false, nil)
                    return
                }

                let result: VaultNode
                if let contents {
                    // Name and content changed in one edit: write the new content under the
                    // new name (create-only), then remove the old entry only if nobody else
                    // changed it. Never leaves two copies of our own edit.
                    if try await session.nameTaken(newName, in: newParentDirId, excluding: current) != nil {
                        throw NSFileProviderError(.filenameCollision)
                    }
                    do {
                        result = try await session.createOrOverwriteFile(parentDirId: newParentDirId, cleartextName: newName, contentsURL: contents, condition: .ifNoneMatch)
                    } catch ObjectStoreError.preconditionFailed {
                        throw NSFileProviderError(.filenameCollision)
                    }
                    do {
                        try await session.store.verify(baseETag.map { .ifMatch($0) } ?? .none, key: current.ciphertextKey)
                        try await session.deleteFile(node: current)
                    } catch ObjectStoreError.preconditionFailed {
                        // The old one changed elsewhere: it stays as the other device's version.
                        log.info?.info("modifyItem kept the remotely changed original after rename+edit")
                    }
                } else {
                    do {
                        result = try await session.moveNode(current, toParentDirId: newParentDirId, newName: newName)
                    } catch VaultError.alreadyExists {
                        throw NSFileProviderError(.filenameCollision)
                    }
                }
                await index.invalidateListing()
                // Encrypted names are part of file identifiers: retire the old one.
                await index.retire(item.itemIdentifier.rawValue)
                await Self.signalChanges(domain: domain)
                completionHandler(VaultItem.file(node: result, parentItemIdentifier: item.parentItemIdentifier).withIdentifier(item.itemIdentifier), [], false, nil)
            }
            progress.completedUnitCount = progress.totalUnitCount
        }, onError: { error in
            log.error?.error("modifyItem failed (no remote commit): \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
            completionHandler(nil, [], false, error)
        })
    }

    // MARK: - Write helpers

    /// Device display name for conflict copies.
    static func deviceName() -> String {
        if let deviceNameOverride { return ConflictName.sanitizeDevice(deviceNameOverride) }
        #if canImport(UIKit)
        return ConflictName.sanitizeDevice(UIDevice.current.name)
        #else
        return ConflictName.sanitizeDevice(ProcessInfo.processInfo.hostName)
        #endif
    }

    /// Tests only: fixed device name for conflict copies.
    nonisolated(unsafe) static var deviceNameOverride: String?
    /// Tests only: record change signals instead of asking fileproviderd.
    nonisolated(unsafe) static var changeSignalOverride: ((NSFileProviderDomain) async -> Void)?

    /// The ETag a file version was built from (nil when unknown).
    static func eTag(from version: NSFileProviderItemVersion) -> String? {
        let text = String(decoding: version.contentVersion, as: UTF8.self)
        return text.isEmpty || text == "0" || text.hasPrefix("dir-") ? nil : text
    }

    /// True when candidate is dirId itself or somewhere below it.
    static func isSameOrDescendant(_ candidate: String, of dirId: String, index: VaultIndex) async throws -> Bool {
        var current = candidate
        var hops = 0
        while !current.isEmpty, hops < 256 {
            if current == dirId { return true }
            guard let info = try await index.directoryInfo(dirId: current, hintParent: nil) else { return false }
            current = info.parentDirId
            hops += 1
        }
        return false
    }

    /// Ask the system to re-run change enumeration (conflict copies, renames).
    static func signalChanges(domain: NSFileProviderDomain) async {
        if let changeSignalOverride {
            await changeSignalOverride(domain)
            return
        }
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try? await manager.signalEnumerator(for: .workingSet)
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        // Large vault folders (photo libraries) need a live Progress heartbeat or
        // Finder kills the provider with Error -36 before remote deletes finish.
        log.info?.info("deleteItem id=\(identifier.rawValue, privacy: .public)")
        return runLongDelete(label: "Deleting from CryptoMako vault") { [index] progress in
            let session = try await index.session()
            guard let parsed = ItemID.parse(identifier) else {
                throw NSFileProviderError(.noSuchItem)
            }
            // Don't delete a file someone else changed since this device last saw it.
            if case .file(let parentDirId, let cipherName) = parsed,
               let base = Self.eTag(from: version),
               let node = try await index.file(parentDirId: parentDirId, cipherName: cipherName) {
                do {
                    try await session.store.verify(.ifMatch(base), key: node.ciphertextKey)
                } catch ObjectStoreError.preconditionFailed {
                    throw NSFileProviderError(.deletionRejected)
                }
            }
            // Delete = move into "CryptoMako Trash" in the vault. Only an item already in
            // the trash, or the trash folder itself, is deleted from the bucket.
            let node = try await Self.currentNode(parsed: parsed, session: session, index: index)
            try await session.trashOrDelete(node, onProgress: { progress.pulse() })
            await index.invalidateListing()
            completionHandler(nil)
        } onError: { error in
            log.error?.error("deleteItem failed: \(logErrorCode(error), privacy: .public) \(error.localizedDescription, privacy: .private)")
            completionHandler(error)
        }
    }

    // MARK: - Helpers


    /// The vault node behind a parsed identifier (folders resolved with their real parent).
    private static func currentNode(
        parsed: ItemIdentifier,
        session: VaultSession,
        index: VaultIndex
    ) async throws -> VaultNode {
        switch parsed {
        case .root:
            throw NSFileProviderError(.noSuchItem)
        case .directory(let dirId, let knownParent):
            return try await resolveDirectory(dirId: dirId, knownParent: knownParent, session: session, index: index)
        case .file(let parentDirId, let cipherName):
            guard let node = try await index.file(parentDirId: parentDirId, cipherName: cipherName) else {
                throw NSFileProviderError(.noSuchItem)
            }
            return node
        }
    }

    private static func isTrashIdentifier(_ id: NSFileProviderItemIdentifier) -> Bool {
        if id == .trashContainer { return true }
        let raw = id.rawValue.lowercased()
        // Defensive: some macOS builds surface trash with alternate raw values.
        return raw == "trash" || raw.hasSuffix("/trash") || raw.contains("trashcontainer")
    }

    private static func remoteDelete(
        parsed: ItemIdentifier,
        session: VaultSession,
        index: VaultIndex,
        onProgress: (@Sendable () -> Void)? = nil
    ) async throws {
        switch parsed {
        case .root:
            throw NSFileProviderError(.noSuchItem)
        case .directory(let dirId, let knownParent):
            let real = try await resolveDirectory(
                dirId: dirId,
                knownParent: knownParent,
                session: session,
                index: index
            )
            try await session.deleteDirectory(node: real, recursive: true, onProgress: onProgress)
        case .file(let parentDirId, let cipherName):
            guard let node = try await index.file(parentDirId: parentDirId, cipherName: cipherName) else {
                throw NSFileProviderError(.noSuchItem)
            }
            try await session.deleteFile(node: node)
            onProgress?()
        }
    }

    /// Resolve a directory's canonical item id including its parent (`d:parent/dir`).
    private static func fullDirectoryIdentifier(
        dirId: String,
        index: VaultIndex
    ) async throws -> NSFileProviderItemIdentifier {
        if dirId.isEmpty { return .rootContainer }
        if let info = try await index.directoryInfo(dirId: dirId, hintParent: nil) {
            return ItemID.directory(dirId: dirId, parentDirId: info.parentDirId)
        }
        return ItemID.directoryIdentifier(dirId: dirId)
    }

    private static func parentDirId(from parent: NSFileProviderItemIdentifier) throws -> String {
        switch ItemID.parse(parent) {
        case .root:
            return ""
        case .directory(let dirId, _):
            return dirId
        default:
            throw NSFileProviderError(.noSuchItem)
        }
    }

    /// Prefer parent embedded in the item id; fall back to DirectoryIndex walk.
    private static func resolveDirectory(
        dirId: String,
        knownParent: String?,
        session: VaultSession,
        index: VaultIndex
    ) async throws -> VaultNode {
        if let knownParent {
            let siblings = try await session.list(dirId: knownParent)
            if let real = siblings.first(where: { $0.dirId == dirId }) {
                return real
            }
            log.error?.error("resolveDirectory miss id=\(dirId, privacy: .public) parent=\(knownParent, privacy: .public)")
        }
        guard let info = try await index.directoryInfo(dirId: dirId, hintParent: knownParent) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let siblings = try await session.list(dirId: info.parentDirId)
        guard let real = siblings.first(where: { $0.dirId == dirId }) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return real
    }

    /// Returns a `Progress` the system can cancel; without one it may kill the
    /// request out from under us on slow links.
    private func run(
        _ body: @escaping () async throws -> Void,
        onError: @escaping (Error) -> Void
    ) -> Progress {
        runUpload(byteCount: 1, fileName: nil, body: { _ in try await body() }, onError: onError)
    }

    /// Upload-shaped Progress so Finder copy sheets track *remote* work.
    /// Note: POSIX writers (rclone) still see local CloudStorage accept speed;
    /// this Progress is what fileproviderd/Finder use for the provider request.
    /// Long recursive deletes need a live Progress or Finder aborts with Error -36.
    private func runLongDelete(
        label: String,
        body: @escaping (Progress) async throws -> Void,
        onError: @escaping (Error) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1_000_000)
        progress.kind = .file
        progress.setUserInfoObject(
            Progress.FileOperationKind.receiving,
            forKey: .fileOperationKindKey
        )
        progress.localizedDescription = label
        let task = Task {
            // Keep fileproviderd alive while MinIO deletes crawl a large tree.
            let heartbeat = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    progress.pulse()
                }
            }
            defer { heartbeat.cancel() }
            do {
                try await body(progress)
                progress.completedUnitCount = progress.totalUnitCount
            } catch {
                onError(error)
                progress.completedUnitCount = progress.totalUnitCount
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private func runUpload(
        byteCount: Int64,
        fileName: String?,
        body: @escaping (Progress) async throws -> Void,
        onError: @escaping (Error) -> Void
    ) -> Progress {
        let total = max(byteCount, 1)
        let progress = Progress(totalUnitCount: total)
        progress.kind = .file
        progress.setUserInfoObject(
            Progress.FileOperationKind.uploading,
            forKey: .fileOperationKindKey
        )
        if let fileName {
            progress.localizedDescription = "Uploading \(fileName) to CryptoMako vault"
        }
        let task = Task {
            do {
                try await body(progress)
                progress.completedUnitCount = total
            } catch {
                onError(error)
                progress.completedUnitCount = total
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}

private extension Progress {
    /// Advance without racing past totalUnitCount so Finder keeps the operation alive.
    func pulse() {
        let next = completedUnitCount + 1
        if next >= totalUnitCount {
            totalUnitCount += 1_000_000
        }
        completedUnitCount = next
    }
}
