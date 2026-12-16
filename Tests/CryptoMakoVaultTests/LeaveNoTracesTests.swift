import Foundation
import Testing
@testable import CryptoMakoShared

/// Fake File Provider domains: records removals, reports pending items.
final class FakeDomains: FileProviderDomainManaging, @unchecked Sendable {
    private let lock = NSLock()
    var registered: [String]
    var pending: [String: Int] = [:]
    var pendingFails = false
    private var removed: [(String, String)] = []

    init(registered: [String]) { self.registered = registered }

    func registeredDomainIdentifiers() async -> [String] { lock.lock(); defer { lock.unlock() }; return registered }

    func pendingItemCount(domainIdentifier: String) async throws -> Int {
        if pendingFails { throw CocoaError(.fileReadUnknown) }
        return pending[domainIdentifier] ?? 0
    }

    func removeDomainDeletingAllData(identifier: String) async throws {
        lock.lock(); defer { lock.unlock() }
        removed.append((identifier, "removeAll"))
        registered.removeAll { $0 == identifier }
    }

    var removals: [(String, String)] { lock.lock(); defer { lock.unlock() }; return removed }
}

/// Scratch "device": app group, tmp, caches, documents.
struct ScratchDevice {
    let root: URL
    let locations: TraceLocations

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("lnt-\(UUID().uuidString)", isDirectory: true)
        let group = root.appendingPathComponent("group", isDirectory: true)
        let tmp = root.appendingPathComponent("tmp", isDirectory: true)
        let caches = root.appendingPathComponent("caches", isDirectory: true)
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        for dir in [group, tmp, caches, docs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        locations = TraceLocations(appGroup: group, temporary: tmp, caches: caches, applicationSupport: nil, documents: docs)
    }

    func write(_ url: URL, _ text: String = "x", age: TimeInterval = 3600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    func exists(_ url: URL?) -> Bool {
        guard let url else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }
}

func makeProfile(_ id: String, domain: String?, noTraces: Bool) -> VaultProfile {
    var p = VaultProfile(id: id, name: id, settings: VaultSettings(endpoint: "https://s3.example", bucket: "b", accessKey: "a"), domainIdentifier: domain)
    p.leaveNoTracesWhenLocked = noTraces
    return p
}

@Suite("Leave no traces when locked")
struct LeaveNoTracesTests {
    @Test func settingDefaultsOffAndForcesKeepInFilesOff() throws {
        var p = VaultProfile(name: "A", settings: VaultSettings())
        #expect(!p.leavesNoTracesWhenLocked)
        #expect(p.staysInFilesWhenAppCloses)
        p.leaveNoTracesWhenLocked = true
        p.keepInFilesWhenAppCloses = true
        #expect(!p.staysInFilesWhenAppCloses)

        var store = VaultProfilesStore(profiles: [p])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vaults-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try store.save(to: url)
        #expect(VaultProfilesStore.load(from: url)?.profiles.first?.leavesNoTracesWhenLocked == true)
        store.profiles[0].leaveNoTracesWhenLocked = nil
        try store.save(to: url)
        #expect(VaultProfilesStore.load(from: url)?.profiles.first?.leavesNoTracesWhenLocked == false)
        let old = #"{"version":1,"profiles":[{"id":"x","name":"X","settings":{}}]}"#
        let decoded = try JSONDecoder.vaultProfiles.decode(VaultProfilesStore.self, from: Data(old.utf8))
        #expect(decoded.profiles.first?.leaveNoTracesWhenLocked == nil)
    }

    @Test func clearRemovesEveryArtifactCategoryForThatVaultOnly() async throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        let a = makeProfile("vault-a", domain: "cryptomako.ios.aaa", noTraces: true)
        let b = makeProfile("vault-b", domain: "cryptomako.ios.bbb", noTraces: false)
        let store = VaultProfilesStore(profiles: [a, b])
        let loc = dev.locations

        let snapA = BackupExclusion.changeFile(domain: "cryptomako.ios.aaa", locations: loc)!
        let snapB = BackupExclusion.changeFile(domain: "cryptomako.ios.bbb", locations: loc)!
        try dev.write(snapA, #"{"folders":{"d":{"f:x":"k|Tax return.pdf"}}}"#)
        try dev.write(snapB, "{}")
        let inboxA = loc.shareInbox!.appendingPathComponent("vault-a/UUID-secret.txt")
        let inboxB = loc.shareInbox!.appendingPathComponent("vault-b/UUID-other.txt")
        try dev.write(inboxA)
        try dev.write(inboxB)
        let sync = #"{"files":{"vault-a/Backups/Docs/salary.pdf":{"size":1,"contentModification":1},"vault-b/Backups/Docs/keep.pdf":{"size":1,"contentModification":1}}}"#
        try dev.write(loc.backupSyncState!, sync)
        try dev.write(loc.transferMetrics!, #"{"currentName":"salary.pdf","lastError":"salary.pdf failed","completedPuts":3}"#)
        let temps = ["cryptomako-open-1", "cryptomako-2.out", "cryptomako-enc-3.c9r", "cryptomako-dirid-4", "cryptomako-keybackup-5", "cryptomako-copy-6.c9r"]
        for t in temps { try dev.write(loc.temporary.appendingPathComponent(t)) }
        try dev.write(loc.caches!.appendingPathComponent("cryptomako-thumb-7"))
        try dev.write(loc.documents!.appendingPathComponent("Inbox/imported.pdf"))
        let unrelated = loc.temporary.appendingPathComponent("other-app.txt")
        try dev.write(unrelated)
        let fresh = loc.temporary.appendingPathComponent("cryptomako-open-fresh")
        try dev.write(fresh, age: 1)

        let domains = FakeDomains(registered: ["cryptomako.ios.aaa", "cryptomako.ios.bbb"])
        let report = await TraceCleaner.clear(profile: a, store: store, includeUnassignedShares: false, removeTemps: true, domains: domains, locations: loc)

        #expect(report.failures.isEmpty)
        #expect(domains.removals.map(\.0) == ["cryptomako.ios.aaa"])
        #expect(domains.removals.map(\.1) == ["removeAll"])
        #expect(await domains.registeredDomainIdentifiers() == ["cryptomako.ios.bbb"])
        #expect(!dev.exists(snapA))
        #expect(dev.exists(snapB))
        #expect(!dev.exists(inboxA))
        #expect(dev.exists(inboxB))
        let state = try JSONSerialization.jsonObject(with: Data(contentsOf: loc.backupSyncState!)) as! [String: Any]
        let files = state["files"] as! [String: Any]
        #expect(files.keys.sorted() == ["vault-b/Backups/Docs/keep.pdf"])
        let metrics = try JSONSerialization.jsonObject(with: Data(contentsOf: loc.transferMetrics!)) as! [String: Any]
        #expect(metrics["currentName"] == nil)
        #expect(metrics["lastError"] == nil)
        #expect(metrics["completedPuts"] as? Int == 3)
        for t in temps { #expect(!dev.exists(loc.temporary.appendingPathComponent(t)), "\(t)") }
        #expect(!dev.exists(loc.caches!.appendingPathComponent("cryptomako-thumb-7")))
        #expect(!dev.exists(loc.documents!.appendingPathComponent("Inbox/imported.pdf")))
        #expect(dev.exists(unrelated))
        // Younger than the minimum age: could be a transfer in flight.
        #expect(dev.exists(fresh))
    }

    @Test func tempsAreKeptWhenAnotherTransferMayOwnThem() async throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        let a = makeProfile("vault-a", domain: "cryptomako.ios.aaa", noTraces: true)
        let temp = dev.locations.temporary.appendingPathComponent("cryptomako-enc-busy.c9r")
        try dev.write(temp)
        await TraceCleaner.clear(profile: a, store: VaultProfilesStore(profiles: [a]), includeUnassignedShares: false, removeTemps: false, domains: FakeDomains(registered: []), locations: dev.locations)
        #expect(dev.exists(temp))
        // Launch sweep: nothing in flight, so even fresh leftovers go.
        await TraceCleaner.clear(profile: a, store: VaultProfilesStore(profiles: [a]), includeUnassignedShares: false, removeTemps: true, tempMinimumAge: 0, domains: FakeDomains(registered: []), locations: dev.locations)
        #expect(!dev.exists(temp))
    }

    @Test func stagedShareImportsCountAsUnsynced() async throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        let a = makeProfile("vault-a", domain: "cryptomako.ios.aaa", noTraces: true)
        try dev.write(dev.locations.shareInbox!.appendingPathComponent("vault-a/UUID-shared.jpg"))
        try dev.write(dev.locations.shareInbox!.appendingPathComponent("UUID-unassigned.jpg"))
        let domains = FakeDomains(registered: ["cryptomako.ios.aaa"])
        let own = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: false, appTransferActive: false, domains: domains, locations: dev.locations)
        #expect(own.stagedShareImports == 1)
        #expect(!own.isEmpty)
        let withUnassigned = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: true, appTransferActive: false, domains: domains, locations: dev.locations)
        #expect(withUnassigned.stagedShareImports == 2)
    }

    @Test func pendingFileProviderItemsBlockAndUnknownFailsClosed() async throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        let a = makeProfile("vault-a", domain: "cryptomako.ios.aaa", noTraces: true)
        let domains = FakeDomains(registered: ["cryptomako.ios.aaa"])
        domains.pending["cryptomako.ios.aaa"] = 2
        let pending = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: false, appTransferActive: false, domains: domains, locations: dev.locations)
        #expect(pending.pendingFileProviderItems == 2)
        #expect(!pending.isEmpty)
        #expect(pending.reasons.contains { $0.contains("2 changes") })

        domains.pending["cryptomako.ios.aaa"] = 0
        domains.pendingFails = true
        let unknown = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: false, appTransferActive: false, domains: domains, locations: dev.locations)
        #expect(unknown.pendingUnknown)
        #expect(!unknown.isEmpty)

        // Domain not registered: no replica, nothing pending.
        let gone = FakeDomains(registered: [])
        gone.pendingFails = true
        let none = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: false, appTransferActive: false, domains: gone, locations: dev.locations)
        #expect(none.isEmpty)

        let busy = await TraceCleaner.unsyncedWork(profile: a, includeUnassignedShares: false, appTransferActive: true, domains: gone, locations: dev.locations)
        #expect(!busy.isEmpty)
    }

    @Test func launchSweepPicksNoTracesVaultsAndDeferredClears() {
        let a = makeProfile("vault-a", domain: nil, noTraces: true)
        let b = makeProfile("vault-b", domain: nil, noTraces: false)
        let c = makeProfile("vault-c", domain: nil, noTraces: false)
        let store = VaultProfilesStore(profiles: [a, b, c])
        #expect(TraceCleaner.launchSweepCandidates(store: store, pending: []).map(\.id) == ["vault-a"])
        #expect(TraceCleaner.launchSweepCandidates(store: store, pending: ["vault-b"]).map(\.id) == ["vault-a", "vault-b"])
    }

    @Test func deferredClearsPersistAcrossLaunches() throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        #expect(PendingTraceClears.load(locations: dev.locations).isEmpty)
        PendingTraceClears.add("vault-a", locations: dev.locations)
        PendingTraceClears.add("vault-b", locations: dev.locations)
        #expect(PendingTraceClears.load(locations: dev.locations) == ["vault-a", "vault-b"])
        PendingTraceClears.remove("vault-a", locations: dev.locations)
        #expect(PendingTraceClears.load(locations: dev.locations) == ["vault-b"])
        PendingTraceClears.remove("vault-b", locations: dev.locations)
        #expect(!dev.exists(dev.locations.pendingClears))
    }

    @Test func noTracesArtifactsAreExcludedFromBackups() throws {
        let dev = try ScratchDevice()
        defer { try? FileManager.default.removeItem(at: dev.root) }
        let a = makeProfile("vault-a", domain: "cryptomako.ios.aaa", noTraces: true)
        let b = makeProfile("vault-b", domain: "cryptomako.ios.bbb", noTraces: false)
        let loc = dev.locations
        let snapA = BackupExclusion.changeFile(domain: "cryptomako.ios.aaa", locations: loc)!
        let snapB = BackupExclusion.changeFile(domain: "cryptomako.ios.bbb", locations: loc)!
        try dev.write(snapA)
        try dev.write(snapB)
        try dev.write(loc.backupSyncState!, "{}")
        try dev.write(loc.transferMetrics!, "{}")
        let inboxA = loc.shareInbox!.appendingPathComponent("vault-a", isDirectory: true)
        try FileManager.default.createDirectory(at: inboxA, withIntermediateDirectories: true)

        BackupExclusion.applyForNoTracesVaults(store: VaultProfilesStore(profiles: [b]), locations: loc)
        #expect(!BackupExclusion.isExcluded(loc.backupSyncState!))

        BackupExclusion.applyForNoTracesVaults(store: VaultProfilesStore(profiles: [a, b]), locations: loc)
        #expect(BackupExclusion.isExcluded(snapA))
        #expect(BackupExclusion.isExcluded(loc.changesDirectory!))
        #expect(BackupExclusion.isExcluded(loc.backupSyncState!))
        #expect(BackupExclusion.isExcluded(loc.transferMetrics!))
        #expect(BackupExclusion.isExcluded(inboxA))
    }

    @Test func uiTextMatchesSpec() {
        #expect(LeaveNoTracesText.settingLabel == "Leave no traces when locked")
        #expect(LeaveNoTracesText.confirmButton == "Lock and clear")
        #expect(LeaveNoTracesText.confirmMessage.contains("Downloaded and cached files"))
    }
}
