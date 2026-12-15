import CryptoMakoS3
import Foundation
import XCTest

/// Thread-safe: vault writes PUT several objects concurrently (task groups).
final class InMemoryStore: ObjectStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data]
    /// Per-key version, so ETags change on every write (needed for If-Match tests).
    private var versions: [String: Int] = [:]
    private var counter = 0

    private func eTag(_ key: String) -> String? {
        lock.withLock { storage[key] == nil ? nil : "v\(versions[key] ?? 0)" }
    }

    func headObject(key: String) async throws -> ListedObject {
        guard let data = objects[key] else { throw ObjectStoreError.notFound(key) }
        return ListedObject(key: key, size: Int64(data.count), eTag: eTag(key))
    }

    var objects: [String: Data] {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set {
            lock.withLock {
                for (key, data) in newValue where storage[key] != data {
                    counter += 1
                    versions[key] = counter
                }
                storage = newValue
            }
        }
    }

    init(objects: [String: Data]) {
        self.storage = objects
    }

    func getObject(key: String) async throws -> Data {
        guard let data = objects[key] else {
            throw ObjectStoreError.notFound(key)
        }
        return data
    }

    func getObject(key: String, to fileURL: URL) async throws {
        let data = try await getObject(key: key)
        try data.write(to: fileURL, options: .atomic)
    }

    func listImmediate(prefix: String) async throws -> PrefixListing {
        var objects: [ListedObject] = []
        var prefixes = Set<String>()
        for (key, data) in self.objects {
            guard key.hasPrefix(prefix) else { continue }
            let rest = String(key.dropFirst(prefix.count))
            if rest.isEmpty { continue }
            if let slash = rest.firstIndex(of: "/") {
                let folder = String(rest[..<slash])
                prefixes.insert(prefix + folder + "/")
            } else {
                objects.append(ListedObject(key: key, size: Int64(data.count), eTag: eTag(key)))
            }
        }
        return PrefixListing(objects: objects, commonPrefixes: prefixes.sorted())
    }

    func putObject(key: String, data: Data) async throws {
        lock.withLock { counter += 1; versions[key] = counter; storage[key] = data }
    }

    func deleteObject(key: String) async throws {
        let removed = lock.withLock { storage.removeValue(forKey: key) }
        guard removed != nil else {
            throw ObjectStoreError.notFound(key)
        }
    }
}
