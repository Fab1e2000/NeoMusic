import Foundation
import Observation

@MainActor
struct SessionTaskBag {
    private struct Entry {
        let cancel: () -> Void
        let wait: () async -> Void
    }

    private var entries: [UUID: Entry] = [:]

    mutating func insert<Value: Sendable, Failure: Error>(_ task: Task<Value, Failure>, id: UUID = UUID()) {
        entries[id] = Entry(cancel: { task.cancel() }, wait: { _ = await task.result })
    }

    mutating func insert<Value: Sendable, Failure: Error>(contentsOf tasks: some Sequence<Task<Value, Failure>>) {
        for task in tasks { insert(task) }
    }

    mutating func remove(_ id: UUID) { entries.removeValue(forKey: id) }

    func cancelAll() {
        for entry in entries.values { entry.cancel() }
    }

    func waitForAll() async {
        for entry in entries.values { await entry.wait() }
    }
}

@MainActor @Observable
final class NeteaseSessionScope {
    private(set) var revision = UUID()
    @ObservationIgnored var onAuthenticationRequired: (() -> Void)?
    @ObservationIgnored private var draining: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var registered = SessionTaskBag()

    func advance() -> UUID {
        revision = UUID()
        return revision
    }

    func isCurrent(_ revision: UUID) -> Bool {
        self.revision == revision && !Task.isCancelled
    }

    func task<Value: Sendable>(_ operation: @escaping @MainActor () async -> Value) -> Task<Value, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.registered.remove(id) }
            return await operation()
        }
        registered.insert(task, id: id)
        return task
    }

    func throwingTask<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value) -> Task<Value, Error> {
        let id = UUID()
        let task = Task { [weak self] in
            defer { self?.registered.remove(id) }
            return try await operation()
        }
        registered.insert(task, id: id)
        return task
    }

    func cancelAndDrain(_ pending: SessionTaskBag = SessionTaskBag(),
        afterCancelling: (() async -> Void)? = nil) -> Task<Void, Never> {
        let active = registered
        registered = SessionTaskBag()
        active.cancelAll()
        pending.cancelAll()
        let previous = draining?.task
        let id = UUID()
        let work = Task { [weak self] in
            defer { if self?.draining?.id == id { self?.draining = nil } }
            await previous?.value
            await afterCancelling?()
            await active.waitForAll()
            await pending.waitForAll()
        }
        draining = (id, work)
        return work
    }

    func report(_ error: any Error, revision: UUID, signedIn: Bool) {
        guard signedIn, isCurrent(revision), error as? NeteaseAccountError == .authenticationRequired else { return }
        onAuthenticationRequired?()
    }

    func authenticationHandler(signedIn: Bool) -> (@MainActor @Sendable () -> Void)? {
        guard signedIn else { return nil }
        let revision = revision
        return { [weak self] in
            self?.report(NeteaseAccountError.authenticationRequired, revision: revision, signedIn: true)
        }
    }
}

@MainActor
final class KeyedPageCacheWriter {
    private struct Key: Hashable {
        let scope: String
        let name: String
    }

    private struct Write {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let cache: NeteasePageCache
    private let session: NeteaseSessionScope
    private var writes: [Key: Write] = [:]

    init(cache: NeteasePageCache, session: NeteaseSessionScope) {
        self.cache = cache
        self.session = session
    }

    func save<Value: Encodable & Sendable>(_ value: Value, scope: String, key: String,
        onFailure: ((any Error) -> Void)? = nil) {
        let entry = Key(scope: scope, name: key)
        let previous = writes[entry]?.task
        let id = UUID()
        let revision = session.revision
        previous?.cancel()
        let task = Task { [weak self, cache, session] in
            defer {
                if self?.writes[entry]?.id == id { self?.writes[entry] = nil }
            }
            await previous?.value
            guard session.isCurrent(revision) else { return }
            do {
                try await cache.save(value, scope: scope, key: key)
            } catch is CancellationError {
            } catch {
                if session.isCurrent(revision) { onFailure?(error) }
            }
        }
        writes[entry] = Write(id: id, task: task)
    }

    func takePending(into bag: inout SessionTaskBag) {
        bag.insert(contentsOf: writes.values.map(\.task))
        writes.removeAll()
    }

    func flush() async {
        let pending = writes.values.map(\.task)
        for task in pending { await task.value }
    }
}

@MainActor
final class ScopedArtworkLoader {
    private struct PendingRequest {
        var demand: NeteaseArtworkCache.Demand
        var notifyCached: Bool
    }

    private struct ActiveTask {
        let id: UUID
        let demand: NeteaseArtworkCache.Demand
        let task: Task<Void, Never>
    }

    let cache: NeteaseArtworkCache
    private let session: NeteaseSessionScope
    private var tasks: [URL: ActiveTask] = [:]
    private var supersededTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingRequests: [URL: PendingRequest] = [:]
    private var pendingRevision: UUID?
    private var readinessWatcher: Task<Void, Never>?
    private var readinessWatcherID: UUID?
    private final class EvictionObservation {
        let token: any NSObjectProtocol
        init(_ token: any NSObjectProtocol) { self.token = token }
        deinit { NotificationCenter.default.removeObserver(token) }
    }
    private var observer: EvictionObservation?
    var scope: (() -> String?)?
    var isReady: (() -> Bool)?
    var onChange: ((Set<URL>) -> Void)?
    var onFailure: ((URL) -> Void)?

    init(cache: NeteaseArtworkCache, session: NeteaseSessionScope) {
        self.cache = cache
        self.session = session
        observer = EvictionObservation(NotificationCenter.default.addObserver(forName: NeteaseArtworkCache.didEvictArtwork,
            object: cache, queue: .main) { [weak self] notification in
                guard let event = NeteaseArtworkCache.eviction(in: notification), !event.urls.isEmpty else { return }
                MainActor.assumeIsolated {
                    guard let self, self.isReady?() == true, event.scope == self.scope?() else { return }
                    self.onChange?(event.urls)
                }
            })
    }

    deinit {
        readinessWatcher?.cancel()
    }

    func cachedURL(_ remote: URL) -> URL? {
        guard let owner = scope?() else { return nil }
        return cache.cachedURL(for: remote, scope: owner)
    }

    func cachedFile(_ remote: URL) async -> URL? {
        guard isReady?() == true, let owner = scope?(), !Task.isCancelled else { return nil }
        let revision = session.revision
        let file = await cache.cachedFileURL(for: remote, scope: owner)
        guard isReady?() == true, session.isCurrent(revision), owner == scope?() else { return nil }
        return file
    }

    func resolveFile(_ remote: URL, cachedOnly: Bool = false,
                     demand: NeteaseArtworkCache.Demand = .foreground) async -> URL? {
        if let existing = await cachedFile(remote) { return existing }
        guard !cachedOnly, isReady?() == true, let owner = scope?(),
              !Task.isCancelled, remote.scheme == "https" else { return nil }
        let revision = session.revision
        guard let file = try? await cache.imageURL(for: remote, scope: owner, demand: demand) else {
            return nil
        }
        guard isReady?() == true, session.isCurrent(revision), owner == scope?() else { return nil }
        PerformanceDiagnostics.event("ArtworkReady")
        onChange?([remote])
        return file
    }

    func request(_ urls: [URL], notifyCached: Bool = true, demand: NeteaseArtworkCache.Demand = .standard) {
        guard !Task.isCancelled else { return }
        guard isReady?() == true, scope?() != nil else {
            enqueuePending(urls, notifyCached: notifyCached, demand: demand)
            return
        }
        if !pendingRequests.isEmpty { flushPending() }
        startRequests(urls, notifyCached: notifyCached, demand: demand)
    }

    func flushPending() {
        guard isReady?() == true, scope?() != nil, !Task.isCancelled else { return }
        readinessWatcher?.cancel()
        readinessWatcher = nil
        readinessWatcherID = nil
        guard !pendingRequests.isEmpty else { return }
        let revision = session.revision
        guard pendingRevision == nil || pendingRevision == revision else {
            pendingRequests.removeAll()
            pendingRevision = nil
            return
        }
        let queued = pendingRequests
        pendingRequests.removeAll()
        pendingRevision = nil
        var grouped: [(demand: NeteaseArtworkCache.Demand, notifyCached: Bool, urls: [URL])] = []
        for (url, entry) in queued {
            if let index = grouped.firstIndex(where: { $0.demand == entry.demand && $0.notifyCached == entry.notifyCached }) {
                grouped[index].urls.append(url)
            } else {
                grouped.append((entry.demand, entry.notifyCached, [url]))
            }
        }
        grouped.sort { $0.demand.rank > $1.demand.rank }
        for batch in grouped {
            startRequests(batch.urls, notifyCached: batch.notifyCached, demand: batch.demand)
        }
    }

    private func enqueuePending(_ urls: [URL], notifyCached: Bool, demand: NeteaseArtworkCache.Demand) {
        let revision = session.revision
        if pendingRevision != revision {
            pendingRequests.removeAll()
            pendingRevision = revision
        }
        var added = false
        for remote in urls where remote.scheme == "https" {
            if var existing = pendingRequests[remote] {
                if demand.rank > existing.demand.rank { existing.demand = demand }
                existing.notifyCached = existing.notifyCached || notifyCached
                pendingRequests[remote] = existing
            } else {
                pendingRequests[remote] = PendingRequest(demand: demand, notifyCached: notifyCached)
            }
            added = true
        }
        if added { ensureReadinessWatcher(for: revision) }
    }

    private func ensureReadinessWatcher(for revision: UUID) {
        guard readinessWatcher == nil, !pendingRequests.isEmpty else { return }
        let watcherID = UUID()
        readinessWatcherID = watcherID
        readinessWatcher = Task { @MainActor [weak self] in
            defer {
                if let self, self.readinessWatcherID == watcherID {
                    self.readinessWatcher = nil
                    self.readinessWatcherID = nil
                }
            }
            var intervalMs = 25
            for _ in 0..<240 {
                guard let self, !Task.isCancelled, self.session.revision == revision, !self.pendingRequests.isEmpty else {
                    return
                }
                if self.isReady?() == true, self.scope?() != nil {
                    self.flushPending()
                    return
                }
                try? await Task.sleep(for: .milliseconds(intervalMs))
                intervalMs = min(intervalMs * 2, 200)
            }
        }
    }

    private func startRequests(_ urls: [URL], notifyCached: Bool, demand: NeteaseArtworkCache.Demand) {
        guard isReady?() == true, let owner = scope?(), !Task.isCancelled else {
            enqueuePending(urls, notifyCached: notifyCached, demand: demand)
            return
        }
        let revision = session.revision
        var seen = Set<URL>()
        var cached = Set<URL>()
        for remote in urls where seen.insert(remote).inserted {
            if cachedURL(remote) != nil { cached.insert(remote); continue }
            guard remote.scheme == "https" else { continue }
            if let existing = tasks[remote] {
                guard demand.rank > existing.demand.rank else { continue }
                supersededTasks[existing.id] = existing.task
            }
            let taskID = UUID()
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.session.revision == revision {
                        if self.tasks[remote]?.id == taskID { self.tasks[remote] = nil }
                        self.supersededTasks[taskID] = nil
                    }
                }
                await self.load(remote, owner: owner, revision: revision, demand: demand)
            }
            tasks[remote] = ActiveTask(id: taskID, demand: demand, task: task)
        }
        if notifyCached, !cached.isEmpty { onChange?(cached) }
    }

    func load(_ remote: URL, owner: String, revision: UUID, demand: NeteaseArtworkCache.Demand) async {
        guard session.isCurrent(revision), owner == scope?() else { return }
        do {
            _ = try await cache.imageURL(for: remote, scope: owner, demand: demand)
            guard session.isCurrent(revision), owner == scope?() else { return }
            PerformanceDiagnostics.event("ArtworkReady")
            onChange?([remote])
        } catch {
            guard session.isCurrent(revision), owner == scope?(), cachedURL(remote) == nil else { return }
            onFailure?(remote)
        }
    }

    func task(for remote: URL) -> Task<Void, Never>? { tasks[remote]?.task }

    func takePending(into bag: inout SessionTaskBag) {
        readinessWatcher?.cancel()
        readinessWatcher = nil
        readinessWatcherID = nil
        pendingRequests.removeAll()
        pendingRevision = nil
        bag.insert(contentsOf: tasks.values.map(\.task))
        bag.insert(contentsOf: supersededTasks.values)
        tasks.removeAll()
        supersededTasks.removeAll()
    }
}
