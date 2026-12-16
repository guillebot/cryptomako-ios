import CryptoMakoS3
import CryptoMakoShared
@testable import CryptoMakoVault
import FileProvider
import Foundation
import UniformTypeIdentifiers
import XCTest

@testable import CryptoMakoFileProviderKit

/// In-memory S3 stand-in for File Provider tests: per-key ETags, fault injection and
/// call counters. Deterministic, no network.
final class FPStore: ObjectStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data]
    private var versions: [String: Int] = [:]
    private var counter = 0
    private var calls: [String: Int] = [:]
    private var _failWhen: (@Sendable (String, String) -> Error?)?
    private var _beforeConditionalPut: (@Sendable (String, WriteCondition) -> Void)?

    init(objects: [String: Data] = [:]) { storage = objects }

    /// Return an error to fail that call (op: get, head, list, put, delete).
    var failWhen: (@Sendable (String, String) -> Error?)? {
        get { lock.withLock { _failWhen } }
        set { lock.withLock { _failWhen = newValue } }
    }

    /// Runs before a conditional PUT checks its condition (simulates another device racing us).
    var beforeConditionalPut: (@Sendable (String, WriteCondition) -> Void)? {
        get { lock.withLock { _beforeConditionalPut } }
        set { lock.withLock { _beforeConditionalPut = newValue } }
    }

    var objects: [String: Data] { lock.withLock { storage } }
    var keys: [String] { objects.keys.sorted() }

    func count(_ op: String) -> Int { lock.withLock { calls[op] ?? 0 } }
    func resetCounts() { lock.withLock { calls = [:] } }

    func set(_ data: Data?, key: String) {
        lock.withLock {
            counter += 1
            versions[key] = counter
            storage[key] = data
        }
    }

    private func enter(_ op: String, _ key: String) throws {
        let hook: (@Sendable (String, String) -> Error?)? = lock.withLock {
            calls[op, default: 0] += 1
            return _failWhen
        }
        if let error = hook?(op, key) { throw error }
    }

    private func eTagLocked(_ key: String) -> String? {
        storage[key] == nil ? nil : "v\(versions[key] ?? 0)"
    }

    func headObject(key: String) async throws -> ListedObject {
        try enter("head", key)
        return try lock.withLock {
            guard let data = storage[key] else { throw ObjectStoreError.notFound(key) }
            return ListedObject(key: key, size: Int64(data.count), eTag: eTagLocked(key))
        }
    }

    func getObject(key: String) async throws -> Data {
        try enter("get", key)
        guard let data = lock.withLock({ storage[key] }) else { throw ObjectStoreError.notFound(key) }
        return data
    }

    func getObject(key: String, to fileURL: URL) async throws {
        try await getObject(key: key).write(to: fileURL, options: .atomic)
    }

    func listImmediate(prefix: String) async throws -> PrefixListing {
        try enter("list", prefix)
        return lock.withLock {
            var objects: [ListedObject] = []
            var prefixes = Set<String>()
            for (key, data) in storage where key.hasPrefix(prefix) {
                let rest = String(key.dropFirst(prefix.count))
                if rest.isEmpty { continue }
                if let slash = rest.firstIndex(of: "/") {
                    prefixes.insert(prefix + String(rest[..<slash]) + "/")
                } else {
                    objects.append(ListedObject(key: key, size: Int64(data.count), eTag: eTagLocked(key)))
                }
            }
            return PrefixListing(objects: objects.sorted { $0.key < $1.key }, commonPrefixes: prefixes.sorted())
        }
    }

    func putObject(key: String, data: Data) async throws {
        try enter("put", key)
        set(data, key: key)
    }

    func putObject(key: String, data: Data, condition: WriteCondition) async throws -> String? {
        if condition != .none { beforeConditionalPut?(key, condition) }
        try await verify(condition, key: key)
        try await putObject(key: key, data: data)
        return lock.withLock { eTagLocked(key) }
    }

    func putObject(key: String, from fileURL: URL, condition: WriteCondition) async throws -> String? {
        try await putObject(key: key, data: Data(contentsOf: fileURL), condition: condition)
    }

    func deleteObject(key: String) async throws {
        try enter("delete", key)
        let removed = lock.withLock { storage.removeValue(forKey: key) }
        guard removed != nil else { throw ObjectStoreError.notFound(key) }
    }
}

/// Template the system hands to createItem / modifyItem.
final class TemplateItem: NSObject, NSFileProviderItem {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType

    init(id: NSFileProviderItemIdentifier = NSFileProviderItemIdentifier("new-\(UUID().uuidString)"),
         parent: NSFileProviderItemIdentifier, name: String, type: UTType = .data) {
        itemIdentifier = id
        parentItemIdentifier = parent
        filename = name
        contentType = type
    }

    /// Same item, moved and/or renamed (what Files sends to modifyItem).
    static func moved(_ item: NSFileProviderItem, to parent: NSFileProviderItemIdentifier? = nil, name: String? = nil) -> TemplateItem {
        TemplateItem(id: item.itemIdentifier, parent: parent ?? item.parentItemIdentifier,
                     name: name ?? item.filename, type: item.contentType ?? .data)
    }
}

enum FPTestError: Error { case noResult }

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ value: T) { _value = value }
    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Resumes a continuation once; counts any extra completion-handler calls.
final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private let extra: Box<Int>
    init(_ c: CheckedContinuation<T, Error>, extra: Box<Int>) { continuation = c; self.extra = extra }
    func resume(_ result: Result<T, Error>) {
        let c: CheckedContinuation<T, Error>? = lock.withLock { defer { continuation = nil }; return continuation }
        if let c { c.resume(with: result) } else { extra.value += 1 }
    }
}

final class EnumObserver: NSObject, NSFileProviderEnumerationObserver, @unchecked Sendable {
    var items: [NSFileProviderItem] = []
    private let done: (Result<([NSFileProviderItem], NSFileProviderPage?), Error>) -> Void
    init(done: @escaping (Result<([NSFileProviderItem], NSFileProviderPage?), Error>) -> Void) { self.done = done }
    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) { items += updatedItems }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { done(.success((items, nextPage))) }
    func finishEnumeratingWithError(_ error: Error) { done(.failure(error)) }
}

struct ChangeBatch {
    var updated: [NSFileProviderItem]
    var deleted: [NSFileProviderItemIdentifier]
    var anchor: NSFileProviderSyncAnchor
    var moreComing: Bool
    var updatedNames: [String] { updated.map(\.filename).sorted() }
}

final class ChangeObserver: NSObject, NSFileProviderChangeObserver, @unchecked Sendable {
    var updated: [NSFileProviderItem] = []
    var deleted: [NSFileProviderItemIdentifier] = []
    private let done: (Result<ChangeBatch, Error>) -> Void
    init(done: @escaping (Result<ChangeBatch, Error>) -> Void) { self.done = done }
    func didUpdate(_ updatedItems: [NSFileProviderItemProtocol]) { updated += updatedItems }
    func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier]) { deleted += deletedItemIdentifiers }
    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        done(.success(ChangeBatch(updated: updated, deleted: deleted, anchor: anchor, moreComing: moreComing)))
    }
    func finishEnumeratingWithError(_ error: Error) { done(.failure(error)) }
}

/// One vault on an FPStore served by a real FileProviderExtension, with the Keychain and
/// S3 unlock replaced by an injected session. Snapshots and unlock markers live in scratch.
final class FPHarness: @unchecked Sendable {
    static let passphrase = "file-provider-tests-passphrase"
    static let location = VaultLocation(endpoint: URL(string: "https://s3.example.invalid")!, region: "us-east-1",
                                        bucket: "bucket", prefix: "vault/", accessKey: "AKIATEST")

    let store: any ObjectStore
    let location: VaultLocation
    let sessionBox: Box<VaultSession?>
    let unlockError = Box<Error?>(nil)
    let unlockCount = Box(0)
    let signals = Box(0)
    let extraCompletions = Box(0)
    let clock: Box<Date>
    let scratch: URL
    let suiteName: String
    let defaults: UserDefaults
    let vaultID: String
    let domain: NSFileProviderDomain
    private(set) var index: VaultIndex!
    private(set) var ext: FileProviderExtension!

    var session: VaultSession { sessionBox.value! }
    var fpStore: FPStore { store as! FPStore }

    init(store: any ObjectStore, location: VaultLocation = FPHarness.location, session: VaultSession,
         vaultName: String = "Photos", scratch: URL? = nil) {
        self.store = store
        self.location = location
        sessionBox = Box(session)
        clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        self.scratch = scratch ?? FileManager.default.temporaryDirectory.appendingPathComponent("cm-fp-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: self.scratch, withIntermediateDirectories: true)
        suiteName = "cm-fp-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        vaultID = "vault-\(UUID().uuidString)"
        domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier("cryptomako.ios.test-\(UUID().uuidString)"),
            displayName: VaultProfile.defaultFilesName(vaultName: vaultName, legacy: false)
        )
        rebuild()
    }

    /// New vault on a fresh FPStore.
    static func make(vaultName: String = "Photos") async throws -> FPHarness {
        let store = FPStore()
        let session = try await VaultCreator.create(store: store, location: location, passphrase: passphrase)
        return FPHarness(store: store, session: session, vaultName: vaultName)
    }

    /// A fresh extension process: new VaultIndex (cold caches) over the same snapshots.
    func rebuild() {
        let box = sessionBox, err = unlockError, count = unlockCount, id = vaultID, clock = clock
        index = VaultIndex(
            domainIdentifier: domain.identifier.rawValue,
            changesDirectory: scratch.appendingPathComponent("changes", isDirectory: true),
            profilesURL: scratch.appendingPathComponent("vaults.json"),
            markerDefaults: defaults,
            now: { clock.value },
            unlocker: {
                count.value += 1
                if let error = err.value { throw error }
                guard let session = box.value else { throw NSFileProviderError(.notAuthenticated) }
                return (session, id)
            }
        )
        ext = FileProviderExtension(domain: domain, index: index)
        let signals = signals
        FileProviderExtension.changeSignalOverride = { _ in signals.value += 1 }
        FileProviderExtension.deviceNameOverride = "Test iPhone"
    }

    /// Another device on the same bucket.
    func otherDevice() async throws -> VaultSession {
        try await VaultSession.unlock(location: location, passphrase: Self.passphrase, store: store)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: scratch)
        FileProviderExtension.changeSignalOverride = nil
        FileProviderExtension.deviceNameOverride = nil
    }

    // MARK: Files on disk

    func tempFile(_ text: String) throws -> URL {
        try tempFile(Data(text.utf8))
    }

    func tempFile(_ data: Data) throws -> URL {
        let url = scratch.appendingPathComponent("src-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    // MARK: Session-side setup (as another client would)

    @discardableResult
    func putFile(_ name: String, _ text: String, in dirId: String = "", via other: VaultSession? = nil) async throws -> VaultNode {
        try await (other ?? session).createOrOverwriteFile(parentDirId: dirId, cleartextName: name, contentsURL: tempFile(text))
    }

    @discardableResult
    func mkdir(_ name: String, in dirId: String = "", via other: VaultSession? = nil) async throws -> VaultNode {
        try await (other ?? session).createDirectory(parentDirId: dirId, cleartextName: name)
    }

    // MARK: Extension calls as async

    func item(_ id: NSFileProviderItemIdentifier) async throws -> NSFileProviderItem {
        let extra = extraCompletions
        return try await withCheckedThrowingContinuation { c in
            let once = Once(c, extra: extra)
            _ = ext.item(for: id, request: NSFileProviderRequest()) { item, error in
                if let error { once.resume(.failure(error)) } else if let item { once.resume(.success(item)) } else { once.resume(.failure(FPTestError.noResult)) }
            }
        }
    }

    func fetch(_ id: NSFileProviderItemIdentifier) async throws -> (data: Data, item: NSFileProviderItem) {
        let extra = extraCompletions
        let (url, item): (URL, NSFileProviderItem) = try await withCheckedThrowingContinuation { c in
            let once = Once<(URL, NSFileProviderItem)>(c, extra: extra)
            _ = ext.fetchContents(for: id, version: nil, request: NSFileProviderRequest()) { url, item, error in
                if let error { once.resume(.failure(error)) } else if let url, let item { once.resume(.success((url, item))) } else { once.resume(.failure(FPTestError.noResult)) }
            }
        }
        defer { try? FileManager.default.removeItem(at: url) }
        return (try Data(contentsOf: url), item)
    }

    func create(_ template: NSFileProviderItem, contents: URL? = nil, options: NSFileProviderCreateItemOptions = []) async throws -> NSFileProviderItem {
        let extra = extraCompletions
        return try await withCheckedThrowingContinuation { c in
            let once = Once(c, extra: extra)
            _ = ext.createItem(basedOn: template, fields: [.filename, .contents], contents: contents, options: options,
                               request: NSFileProviderRequest()) { item, _, _, error in
                if let error { once.resume(.failure(error)) } else if let item { once.resume(.success(item)) } else { once.resume(.failure(FPTestError.noResult)) }
            }
        }
    }

    func createFile(_ name: String, _ text: String, in parent: NSFileProviderItemIdentifier = .rootContainer,
                    options: NSFileProviderCreateItemOptions = []) async throws -> NSFileProviderItem {
        try await create(TemplateItem(parent: parent, name: name, type: .plainText), contents: tempFile(text), options: options)
    }

    func createFolder(_ name: String, in parent: NSFileProviderItemIdentifier = .rootContainer,
                      options: NSFileProviderCreateItemOptions = []) async throws -> NSFileProviderItem {
        try await create(TemplateItem(parent: parent, name: name, type: .folder), options: options)
    }

    func modify(_ item: NSFileProviderItem, base: NSFileProviderItemVersion? = nil, fields: NSFileProviderItemFields,
                contents: URL? = nil) async throws -> NSFileProviderItem {
        let extra = extraCompletions
        let version = base ?? item.itemVersion ?? NSFileProviderItemVersion()
        return try await withCheckedThrowingContinuation { c in
            let once = Once(c, extra: extra)
            _ = ext.modifyItem(item, baseVersion: version, changedFields: fields, contents: contents, options: [],
                               request: NSFileProviderRequest()) { item, _, _, error in
                if let error { once.resume(.failure(error)) } else if let item { once.resume(.success(item)) } else { once.resume(.failure(FPTestError.noResult)) }
            }
        }
    }

    func delete(_ id: NSFileProviderItemIdentifier, base: NSFileProviderItemVersion = NSFileProviderItemVersion()) async throws {
        let extra = extraCompletions
        let _: Bool = try await withCheckedThrowingContinuation { c in
            let once = Once(c, extra: extra)
            _ = ext.deleteItem(identifier: id, baseVersion: base, options: [], request: NSFileProviderRequest()) { error in
                if let error { once.resume(.failure(error)) } else { once.resume(.success(true)) }
            }
        }
    }

    func enumerator(_ id: NSFileProviderItemIdentifier) throws -> NSFileProviderEnumerator {
        try ext.enumerator(for: id, request: NSFileProviderRequest())
    }

    func list(_ id: NSFileProviderItemIdentifier = .rootContainer) async throws -> (items: [NSFileProviderItem], next: NSFileProviderPage?) {
        let e = try enumerator(id)
        defer { e.invalidate() }
        let result: ([NSFileProviderItem], NSFileProviderPage?) = try await withCheckedThrowingContinuation { c in
            let once = Once<([NSFileProviderItem], NSFileProviderPage?)>(c, extra: extraCompletions)
            let observer = EnumObserver { once.resume($0) }
            e.enumerateItems(for: observer, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
        }
        return (result.0, result.1)
    }

    func names(_ id: NSFileProviderItemIdentifier = .rootContainer) async throws -> [String] {
        try await list(id).items.map(\.filename).sorted()
    }

    func child(_ name: String, of id: NSFileProviderItemIdentifier = .rootContainer) async throws -> NSFileProviderItem {
        guard let item = try await list(id).items.first(where: { $0.filename == name }) else {
            XCTFail("no \(name) in \(id.rawValue)")
            throw FPTestError.noResult
        }
        return item
    }

    func changes(_ id: NSFileProviderItemIdentifier = .rootContainer, from anchor: NSFileProviderSyncAnchor) async throws -> ChangeBatch {
        let e = try enumerator(id)
        defer { e.invalidate() }
        return try await withCheckedThrowingContinuation { c in
            let once = Once<ChangeBatch>(c, extra: extraCompletions)
            let observer = ChangeObserver { once.resume($0) }
            e.enumerateChanges?(for: observer, from: anchor)
        }
    }

    func requireAnchor(_ id: NSFileProviderItemIdentifier = .rootContainer, file: StaticString = #filePath, line: UInt = #line) async throws -> NSFileProviderSyncAnchor {
        guard let anchor = try await anchor(id) else {
            XCTFail("no sync anchor", file: file, line: line)
            throw FPTestError.noResult
        }
        return anchor
    }

    func anchor(_ id: NSFileProviderItemIdentifier = .rootContainer) async throws -> NSFileProviderSyncAnchor? {
        let e = try enumerator(id)
        defer { e.invalidate() }
        return await withCheckedContinuation { c in
            e.currentSyncAnchor? { c.resume(returning: $0) }
        }
    }
}

func XCTAssertFPError(_ error: Error, _ code: NSFileProviderError.Code, file: StaticString = #filePath, line: UInt = #line) {
    let ns = error as NSError
    XCTAssertEqual(ns.domain, NSFileProviderErrorDomain, "\(error)", file: file, line: line)
    XCTAssertEqual(ns.code, code.rawValue, "\(error)", file: file, line: line)
}

func expectFPError<T>(_ code: NSFileProviderError.Code, file: StaticString = #filePath, line: UInt = #line,
                      _ body: () async throws -> T) async {
    do {
        _ = try await body()
        XCTFail("expected \(code)", file: file, line: line)
    } catch {
        XCTAssertFPError(error, code, file: file, line: line)
    }
}

func parsed(_ id: NSFileProviderItemIdentifier) -> ItemIdentifier? { ItemID.parse(id) }

