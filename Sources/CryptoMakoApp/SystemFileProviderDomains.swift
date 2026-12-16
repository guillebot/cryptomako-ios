import FileProvider
import Foundation
import CryptoMakoShared

/// The real File Provider domains.
struct SystemFileProviderDomains: FileProviderDomainManaging {
    func registeredDomainIdentifiers() async -> [String] {
        ((try? await NSFileProviderManager.domains()) ?? []).map(\.identifier.rawValue)
    }

    private func domain(_ identifier: String) -> NSFileProviderDomain {
        NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(identifier), displayName: identifier)
    }

    /// Counts items the system still has to upload. Read-only.
    func pendingItemCount(domainIdentifier: String) async throws -> Int {
        guard let manager = NSFileProviderManager(for: domain(domainIdentifier)) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let enumerator = manager.enumeratorForPendingItems()
        defer { enumerator.invalidate() }
        let counter = PendingCounter()
        return try await withCheckedThrowingContinuation { continuation in
            enumerator.enumerateItems(for: counter.observer { result in
                continuation.resume(with: result)
            }, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByDate as Data))
        }
    }

    func removeDomainDeletingAllData(identifier: String) async throws {
        let target = domain(identifier)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSFileProviderManager.remove(target, mode: .removeAll) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
}

private final class PendingCounter: NSObject, @unchecked Sendable {}

private final class PendingObserver: NSObject, NSFileProviderEnumerationObserver {
    private let lock = NSLock()
    private var count = 0
    private var finished = false
    private let done: (Result<Int, Error>) -> Void

    init(done: @escaping (Result<Int, Error>) -> Void) { self.done = done }

    func didEnumerate(_ updatedItems: [NSFileProviderItemProtocol]) {
        lock.withLock { count += updatedItems.count }
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        // One page is enough to know whether anything is pending; a next page means more.
        let more = nextPage != nil
        finish(.success(lock.withLock { max(count, more ? count + 1 : count) }))
    }

    func finishEnumeratingWithError(_ error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<Int, Error>) {
        let first: Bool = lock.withLock {
            if finished { return false }
            finished = true
            return true
        }
        if first { done(result) }
    }
}

private extension PendingCounter {
    func observer(done: @escaping (Result<Int, Error>) -> Void) -> NSFileProviderEnumerationObserver {
        PendingObserver(done: done)
    }
}
