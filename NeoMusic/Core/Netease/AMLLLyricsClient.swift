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
    private static let requestTimeout: TimeInterval = 4.0
    private static let negativeCacheTTL: TimeInterval = 24 * 60 * 60
    private static let maxMemoryCacheEntries = 64

    private let session: URLSession
    private let cacheDirectory: URL
    private let endpoints: [@Sendable (Int64) -> URL?]
    private let negativeTTL: TimeInterval
    private var memoryHits: [(id: Int64, document: LyricsDocument)] = []
    private var memoryMisses: [Int64: Date] = [:]
    private var inFlight: [Int64: Task<LyricsDocument?, Never>] = [:]
    private var didPrepareDirectory = false
    private var didLoadMissIndex = false

    init(
        session: URLSession? = nil,
        cacheDirectory: URL = AppStoragePaths.amllLyricsCache,
        endpoints: [@Sendable (Int64) -> URL?]? = nil,
        negativeTTL: TimeInterval = AMLLLyricsClient.negativeCacheTTL
    ) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.requestTimeout
            config.timeoutIntervalForResource = Self.requestTimeout * 2
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
        self.cacheDirectory = cacheDirectory
        self.endpoints = endpoints ?? Self.mirrorTemplates
        self.negativeTTL = negativeTTL
    }

    /// Returns a word-timed `LyricsDocument` from AMLL if available, or `nil` when not found / unavailable.
    func wordTimedLyrics(songID: Int64, cachedOnly: Bool = false) async -> LyricsDocument? {
        guard songID > 0 else { return nil }
        if let cached = cachedInMemory(songID) { return cached }
        if let fromDisk = loadDiskHit(songID) {
            rememberHit(fromDisk, for: songID)
            return fromDisk
        }
        guard !cachedOnly else { return nil }
        loadMissIndexIfNeeded()
        if let missedAt = memoryMisses[songID], Date().timeIntervalSince(missedAt) < negativeTTL {
            return nil
        }

        if let existing = inFlight[songID] {
            return await existing.value
        }

        let task = Task<LyricsDocument?, Never> {
            await self.fetchAndStore(songID: songID)
        }
        inFlight[songID] = task
        let result = await task.value
        if inFlight[songID] == task {
            inFlight.removeValue(forKey: songID)
        }
        return result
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
            saveDiskHit(data, songID: songID)
            rememberHit(document, for: songID)
            if memoryMisses.removeValue(forKey: songID) != nil {
                persistMissIndex()
            }
            return document
        case .notFound:
            memoryMisses[songID] = Date()
            pruneAndPersistMissIndex()
            return nil
        case .transientFailure:
            return nil
        }
    }

    private enum FetchOutcome: Sendable {
        case hit(Data, LyricsDocument)
        case notFound
        case transientFailure
    }

    private func fetchAndStore(songID: Int64) async -> LyricsDocument? {
        let outcome = await Self.downloadWordTimedTTML(songID: songID, endpoints: endpoints, session: session)
        return recordResult(outcome, for: songID)
    }

    private static func downloadWordTimedTTML(
        songID: Int64,
        endpoints: [@Sendable (Int64) -> URL?],
        session: URLSession
    ) async -> FetchOutcome {
        var sawNotFound = false
        for makeURL in endpoints {
            if Task.isCancelled { return .transientFailure }
            guard let url = makeURL(songID) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = Self.requestTimeout
            request.setValue("application/ttml+xml, application/xml, text/xml;q=0.9, */*;q=0.1", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                switch http.statusCode {
                case 200:
                    let document = LyricsDocument.parseTTML(data, source: "AMLL 逐词库")
                    if document.hasWordTimings {
                        return .hit(data, document)
                    }
                    // File exists in AMLL DB but has no word-level timings: treat as miss.
                    return .notFound
                case 404:
                    sawNotFound = true
                    return .notFound
                default:
                    continue
                }
            } catch {
                if Task.isCancelled { return .transientFailure }
                continue
            }
        }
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

    private func loadMissIndexIfNeeded() {
        guard !didLoadMissIndex else { return }
        didLoadMissIndex = true
        guard let data = try? Data(contentsOf: missIndexURL),
              let raw = try? JSONDecoder().decode([String: TimeInterval].self, from: data) else {
            return
        }
        let now = Date()
        for (key, timestamp) in raw {
            guard let id = Int64(key) else { continue }
            let date = Date(timeIntervalSince1970: timestamp)
            if now.timeIntervalSince(date) < negativeTTL {
                memoryMisses[id] = date
            }
        }
    }

    private func pruneAndPersistMissIndex() {
        let now = Date()
        memoryMisses = memoryMisses.filter { now.timeIntervalSince($0.value) < negativeTTL }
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
