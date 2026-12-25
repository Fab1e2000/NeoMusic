import Foundation

/// Fetches and caches community word-by-word TTML lyrics from AMLL TTML DataBase
/// (`amll-dev/amll-ttml-db/ncm-lyrics/{songID}.ttml`) by NetEase song ID.
///
/// Designed as a non-blocking, silent fallback enhancer:
/// - Hit results are cached on disk (`Caches/AMLLLyrics`) for instant repeat & offline playback.
/// - Confirmed 404 misses are negatively cached for 24 hours to avoid redundant requests.
/// - Transient network errors / timeouts fall back to the secondary mirror, and fail silently
///   so playback falls back to ordinary lyrics without delaying or surfacing errors.
actor AMLLLyricsClient {
    static let shared = AMLLLyricsClient()

    private static let mirrorTemplates: [@Sendable (Int64) -> URL?] = [
        { URL(string: "https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/ncm-lyrics/\($0).ttml") },
        { URL(string: "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/ncm-lyrics/\($0).ttml") },
    ]
    static let defaultRequestTimeout: TimeInterval = 2.0
    private static let negativeCacheTTL: TimeInterval = 24 * 60 * 60
    static let defaultTransientCooldownTTL: TimeInterval = 180
    private static let maxMemoryCacheEntries = 64

    private struct InFlightEntry {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<LyricsDocument?, Never>]
    }

    private let session: URLSession
    private let cacheDirectory: URL
    private let endpoints: [@Sendable (Int64) -> URL?]
    private let requestTimeout: TimeInterval
    private let negativeTTL: TimeInterval
    private let transientCooldownTTL: TimeInterval
    private let now: @Sendable () -> Date
    private var memoryHits: [(id: Int64, document: LyricsDocument)] = []
    private var memoryMisses: [Int64: Date] = [:]
    private var inFlight: [Int64: InFlightEntry] = [:]
    private var transientCooldownUntil: Date?
    private var sawOfflineRead = false
    private var lastObservedToggleState: Bool
    private var didPrepareDirectory = false
    private var didLoadMissIndex = false
    nonisolated(unsafe) private var defaultsObserver: (any NSObjectProtocol)?

    init(
        session: URLSession? = nil,
        cacheDirectory: URL = AppStoragePaths.amllLyricsCache,
        endpoints: [@Sendable (Int64) -> URL?]? = nil,
        requestTimeout: TimeInterval = AMLLLyricsClient.defaultRequestTimeout,
        negativeTTL: TimeInterval = AMLLLyricsClient.negativeCacheTTL,
        transientCooldownTTL: TimeInterval = AMLLLyricsClient.defaultTransientCooldownTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.requestTimeout = requestTimeout
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = requestTimeout
            config.timeoutIntervalForResource = requestTimeout * 2
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
        self.cacheDirectory = cacheDirectory
        self.endpoints = endpoints ?? Self.mirrorTemplates
        self.negativeTTL = negativeTTL
        self.transientCooldownTTL = transientCooldownTTL
        self.now = now
        self.lastObservedToggleState = UserDefaults.standard.bool(forKey: AppDefaultsKey.amllLyricsEnabled)
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let enabled = UserDefaults.standard.bool(forKey: AppDefaultsKey.amllLyricsEnabled)
            Task { await self.handleToggleObservation(enabled: enabled) }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    func resetTransientCooldown() {
        transientCooldownUntil = nil
    }

    private func handleToggleObservation(enabled: Bool) {
        guard enabled != lastObservedToggleState else { return }
        lastObservedToggleState = enabled
        transientCooldownUntil = nil
    }

    /// Returns a word-timed `LyricsDocument` from AMLL if available, or `nil` when not found / unavailable.
    func wordTimedLyrics(songID: Int64, cachedOnly: Bool = false) async -> LyricsDocument? {
        guard songID > 0 else { return nil }
        if let cached = cachedInMemory(songID) { return cached }
        if let fromDisk = loadDiskHit(songID) {
            rememberHit(fromDisk, for: songID)
            return fromDisk
        }
        if cachedOnly {
            sawOfflineRead = true
            return nil
        }
        if sawOfflineRead {
            sawOfflineRead = false
            transientCooldownUntil = nil
        }
        let currentTime = now()
        loadMissIndexIfNeeded(now: currentTime)
        if let missedAt = memoryMisses[songID], currentTime.timeIntervalSince(missedAt) < negativeTTL {
            return nil
        }
        if let cooldownUntil = transientCooldownUntil {
            if currentTime < cooldownUntil {
                return nil
            }
            transientCooldownUntil = nil
        }
        guard !Task.isCancelled else { return nil }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueueWaiter(
                    songID: songID,
                    waiterID: waiterID,
                    isCancelled: Task.isCancelled,
                    continuation: continuation
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(songID: songID, waiterID: waiterID) }
        }
    }

    private func enqueueWaiter(
        songID: Int64,
        waiterID: UUID,
        isCancelled: Bool,
        continuation: CheckedContinuation<LyricsDocument?, Never>
    ) {
        guard !isCancelled else {
            continuation.resume(returning: nil)
            return
        }
        if var entry = inFlight[songID] {
            entry.waiters[waiterID] = continuation
            inFlight[songID] = entry
            return
        }
        let entryID = UUID()
        let task = Task<Void, Never> {
            await self.runFetch(songID: songID, entryID: entryID)
        }
        inFlight[songID] = InFlightEntry(
            id: entryID,
            task: task,
            waiters: [waiterID: continuation]
        )
    }

    private func cancelWaiter(songID: Int64, waiterID: UUID) {
        guard var entry = inFlight[songID],
              let continuation = entry.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(returning: nil)
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: songID)
            entry.task.cancel()
        } else {
            inFlight[songID] = entry
        }
    }

    private func runFetch(songID: Int64, entryID: UUID) async {
        let outcome = await Self.downloadWordTimedTTML(
            songID: songID,
            endpoints: endpoints,
            session: session,
            requestTimeout: requestTimeout
        )
        let result = recordResult(outcome, for: songID)
        guard let entry = inFlight[songID], entry.id == entryID else { return }
        inFlight.removeValue(forKey: songID)
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func cachedInMemory(_ songID: Int64) -> LyricsDocument? {
        guard let index = memoryHits.firstIndex(where: { $0.id == songID }) else { return nil }
        let entry = memoryHits.remove(at: index)
        memoryHits.append(entry)
        return entry.document
    }

    private func rememberHit(_ document: LyricsDocument, for songID: Int64) {
        memoryMisses.removeValue(forKey: songID)
        if let index = memoryHits.firstIndex(where: { $0.id == songID }) {
            memoryHits.remove(at: index)
        }
        memoryHits.append((songID, document))
        if memoryHits.count > Self.maxMemoryCacheEntries {
            memoryHits.removeFirst()
        }
    }

    private func recordResult(_ outcome: FetchOutcome, for songID: Int64) -> LyricsDocument? {
        switch outcome {
        case .hit(let data, let document):
            transientCooldownUntil = nil
            saveDiskHit(data, songID: songID)
            rememberHit(document, for: songID)
            if memoryMisses.removeValue(forKey: songID) != nil {
                persistMissIndex()
            }
            return document
        case .notFound:
            transientCooldownUntil = nil
            memoryMisses[songID] = now()
            pruneAndPersistMissIndex()
            return nil
        case .transientFailure:
            if transientCooldownTTL > 0 {
                transientCooldownUntil = now().addingTimeInterval(transientCooldownTTL)
            }
            return nil
        case .cancelled:
            return nil
        }
    }

    private enum FetchOutcome: Sendable {
        case hit(Data, LyricsDocument)
        case notFound
        case transientFailure
        case cancelled
    }

    private static func downloadWordTimedTTML(
        songID: Int64,
        endpoints: [@Sendable (Int64) -> URL?],
        session: URLSession,
        requestTimeout: TimeInterval
    ) async -> FetchOutcome {
        var sawNotFound = false
        for makeURL in endpoints {
            if Task.isCancelled { return .cancelled }
            guard let url = makeURL(songID) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = requestTimeout
            request.setValue("application/ttml+xml, application/xml, text/xml;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request)
                if Task.isCancelled { return .cancelled }
                guard let http = response as? HTTPURLResponse else { continue }
                switch http.statusCode {
                case 200:
                    let parsed = LyricsDocument.parseTTMLResult(data, source: "AMLL 逐词库")
                    if parsed.document.hasWordTimings {
                        return .hit(data, parsed.document)
                    }
                    guard parsed.isValidTTML else {
                        // Non-TTML 200 payload (e.g. captive portal HTML): fall back to secondary mirror.
                        continue
                    }
                    // File exists in AMLL DB but has no word-level timings: treat as miss.
                    return .notFound
                case 404:
                    sawNotFound = true
                    return .notFound
                default:
                    continue
                }
            } catch is CancellationError {
                return .cancelled
            } catch let urlError as URLError where urlError.code == .cancelled {
                return .cancelled
            } catch {
                if Task.isCancelled { return .cancelled }
                continue
            }
        }
        if Task.isCancelled { return .cancelled }
        return sawNotFound ? .notFound : .transientFailure
    }

    private func prepareDirectoryIfNeeded() {
        guard !didPrepareDirectory else { return }
        try? AppStoragePaths.prepareCacheDirectory(cacheDirectory)
        didPrepareDirectory = true
    }

    private func hitFileURL(for songID: Int64) -> URL {
        cacheDirectory.appending(path: "\(songID).ttml", directoryHint: .notDirectory)
    }

    private var missIndexURL: URL {
        cacheDirectory.appending(path: "misses.json", directoryHint: .notDirectory)
    }

    private func loadDiskHit(_ songID: Int64) -> LyricsDocument? {
        let url = hitFileURL(for: songID)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        let document = LyricsDocument.parseTTML(data, source: "AMLL 逐词库")
        guard document.hasWordTimings else { return nil }
        return document
    }

    private func saveDiskHit(_ data: Data, songID: Int64) {
        prepareDirectoryIfNeeded()
        try? data.write(to: hitFileURL(for: songID), options: .atomic)
    }

    private func loadMissIndexIfNeeded(now currentTime: Date) {
        guard !didLoadMissIndex else { return }
        didLoadMissIndex = true
        guard let data = try? Data(contentsOf: missIndexURL),
              let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else {
            return
        }
        for (key, timestamp) in raw {
            guard let id = Int64(key) else { continue }
            let date = Date(timeIntervalSince1970: timestamp)
            if currentTime.timeIntervalSince(date) < negativeTTL {
                memoryMisses[id] = date
            }
        }
    }

    private func pruneAndPersistMissIndex() {
        let currentTime = now()
        memoryMisses = memoryMisses.filter { currentTime.timeIntervalSince($0.value) < negativeTTL }
        if memoryMisses.count > 2048 {
            let kept = memoryMisses.sorted { $0.value > $1.value }.prefix(1024)
            memoryMisses = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        persistMissIndex()
    }

    private func persistMissIndex() {
        prepareDirectoryIfNeeded()
        let encoded = Dictionary(uniqueKeysWithValues: memoryMisses.map { (String($0.key), $0.value.timeIntervalSince1970) })
        if let data = try? JSONEncoder().encode(encoded) {
            try? data.write(to: missIndexURL, options: .atomic)
        }
    }
}
