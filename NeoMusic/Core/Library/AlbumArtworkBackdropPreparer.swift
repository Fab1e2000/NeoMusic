import FrontAMCore
import Foundation
import CryptoKit

actor AlbumArtworkBackdropPreparer {
    static let shared = AlbumArtworkBackdropPreparer(cacheURL: AppStoragePaths.artworkBackdrops, writeBatchSize: 32)
    static let cacheVersion = 2

    private struct Snapshot: Codable {
        let version: Int
        let colors: [String: AlbumArtworkBackdrop?]
        var insertionOrder: [String]? = nil
    }

    struct PreparedArtwork: Sendable {
        let key: String
        let color: AlbumArtworkBackdrop?
    }

    private var colors: [String: AlbumArtworkBackdrop?] = [:]
    private var insertionOrder: [String] = []
    private var pendingChanges = 0
    private var loaded = false
    private var excludedFromBackup = false
    private let cacheURL: URL?
    private let entryLimit: Int
    private let writeBatchSize: Int
    private let extract: @Sendable (Data) -> AlbumArtworkBackdrop?

    init(cacheURL: URL? = nil, entryLimit: Int = 4_096, writeBatchSize: Int = 1,
         extract: @escaping @Sendable (Data) -> AlbumArtworkBackdrop? = { AlbumArtworkBackdrop.extract(from: $0) }) {
        self.cacheURL = cacheURL
        self.entryLimit = max(1, entryLimit)
        self.writeBatchSize = max(1, writeBatchSize)
        self.extract = extract
    }

    private func loadPersistedColors() throws {
        try Task.checkCancellation()
        guard !loaded else { return }
        if let cacheURL, let snapshot = try? AtomicJSONStore.read(Snapshot.self, from: cacheURL),
           snapshot.version == Self.cacheVersion {
            colors = snapshot.colors
            var known = Set<String>()
            insertionOrder = (snapshot.insertionOrder ?? []).filter {
                colors.index(forKey: $0) != nil && known.insert($0).inserted
            }
            insertionOrder += colors.keys.filter { !known.contains($0) }.sorted()
            trim()
        }
        loaded = true
    }

    func cachedColor(forKey key: String) throws -> (found: Bool, color: AlbumArtworkBackdrop?) {
        try loadPersistedColors()
        if let value = colors[key] { return (true, value) }
        return (false, nil)
    }

    func cachedColors(for keys: Set<String>) throws -> [String: AlbumArtworkBackdrop?] {
        try loadPersistedColors()
        if colors.count < keys.count { return colors.filter { keys.contains($0.key) } }
        return keys.reduce(into: [:]) { result, key in
            if let color = colors[key] { result.updateValue(color, forKey: key) }
        }
    }

    func preparePrehashed(key: String, data: Data, flushWhenReady: Bool = true) async throws -> AlbumArtworkBackdrop? {
        try loadPersistedColors()
        if let existing = colors[key] { return existing }
        let extract = self.extract
        let color = await Self.extractOffActor(data, using: extract)
        try Task.checkCancellation()
        if colors.index(forKey: key) == nil {
            colors.updateValue(color, forKey: key)
            insertionOrder.append(key)
            pendingChanges += 1
            trim()
            if flushWhenReady, pendingChanges >= writeBatchSize { flush() }
        }
        return colors[key] ?? color
    }

    func prepare(_ artworkByID: [String: Data]) async throws -> [String: AlbumArtworkBackdrop] {
        let results = try await prepareArtwork(artworkByID)
        let replacement = Dictionary(results.values.map { ($0.key, $0.color) }, uniquingKeysWith: { first, _ in first })
        if replacement != colors {
            colors = replacement
            insertionOrder = replacement.keys.sorted()
            pendingChanges += 1
            trim()
        }
        flush()
        return results.compactMapValues(\.color)
    }

    func prepareAdditionalArtwork(_ artworkByID: [String: Data]) async throws -> [String: AlbumArtworkBackdrop] {
        try await prepareAdditionalContent(artworkByID).compactMapValues(\.color)
    }

    func prepareAdditionalContent(_ artworkByID: [String: Data], flushWhenReady: Bool = true) async throws -> [String: PreparedArtwork] {
        let results = try await prepareArtwork(artworkByID)
        let additions = Dictionary(results.values.map { ($0.key, $0.color) }, uniquingKeysWith: { first, _ in first })
        for key in additions.keys.sorted() where colors.index(forKey: key) == nil {
            colors.updateValue(additions[key] ?? nil, forKey: key)
            insertionOrder.append(key)
            pendingChanges += 1
        }
        trim()
        if flushWhenReady, pendingChanges >= writeBatchSize { flush() }
        return results
    }

    func flush() {
        guard pendingChanges > 0, let cacheURL,
              (try? AtomicJSONStore.write(Snapshot(version: Self.cacheVersion, colors: colors, insertionOrder: insertionOrder),
                                          to: cacheURL)) != nil else { return }
        if !excludedFromBackup {
            AppStoragePaths.excludeFromBackup(cacheURL)
            excludedFromBackup = true
        }
        pendingChanges = 0
    }

    private func trim() {
        let excess = insertionOrder.count - entryLimit
        guard excess > 0 else { return }
        for key in insertionOrder.prefix(excess) { colors.removeValue(forKey: key) }
        insertionOrder.removeFirst(excess)
        pendingChanges += excess
    }

    @concurrent
    private static func extractOffActor(_ data: Data, using extract: @Sendable (Data) -> AlbumArtworkBackdrop?) async -> AlbumArtworkBackdrop? {
        guard !Task.isCancelled else { return nil }
        return extract(data)
    }

    private func prepareArtwork(_ artworkByID: [String: Data]) async throws -> [String: PreparedArtwork] {
        try loadPersistedColors()
        guard !artworkByID.isEmpty else { return [:] }
        var idToKey: [String: String] = Dictionary(minimumCapacity: artworkByID.count)
        var uncachedByKey: [String: Data] = [:]
        var resolvedByKey: [String: AlbumArtworkBackdrop?] = [:]
        for (id, data) in artworkByID {
            try Task.checkCancellation()
            let key = SHA256.hexDigest(of: data)
            idToKey[id] = key
            if let existing = colors[key] {
                resolvedByKey.updateValue(existing, forKey: key)
            } else if uncachedByKey[key] == nil {
                uncachedByKey[key] = data
            }
        }
        if !uncachedByKey.isEmpty {
            let extract = self.extract
            let pairs = Array(uncachedByKey)
            let maxConcurrency = 6
            try await withThrowingTaskGroup(of: (String, AlbumArtworkBackdrop?).self) { group in
                var nextIndex = 0
                for _ in 0..<min(maxConcurrency, pairs.count) {
                    let (key, data) = pairs[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        return (key, await Self.extractOffActor(data, using: extract))
                    }
                }
                while let (key, color) = try await group.next() {
                    resolvedByKey.updateValue(color, forKey: key)
                    if nextIndex < pairs.count {
                        let (nextKey, nextData) = pairs[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            try Task.checkCancellation()
                            return (nextKey, await Self.extractOffActor(nextData, using: extract))
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        var results: [String: PreparedArtwork] = Dictionary(minimumCapacity: artworkByID.count)
        for (id, key) in idToKey {
            results[id] = PreparedArtwork(key: key, color: resolvedByKey[key] ?? nil)
        }
        return results
    }
}
