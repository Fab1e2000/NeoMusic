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

    func cachedColors(for keys: Set<String>) throws -> [String: AlbumArtworkBackdrop?] {
        try loadPersistedColors()
        if colors.count < keys.count { return colors.filter { keys.contains($0.key) } }
        return keys.reduce(into: [:]) { result, key in
            if let color = colors[key] { result.updateValue(color, forKey: key) }
        }
    }

    func prepare(_ artworkByID: [String: Data]) throws -> [String: AlbumArtworkBackdrop] {
        let results = try prepareArtwork(artworkByID)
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

    func prepareAdditionalArtwork(_ artworkByID: [String: Data]) throws -> [String: AlbumArtworkBackdrop] {
        try prepareAdditionalContent(artworkByID).compactMapValues(\.color)
    }

    func prepareAdditionalContent(_ artworkByID: [String: Data], flushWhenReady: Bool = true) throws -> [String: PreparedArtwork] {
        let results = try prepareArtwork(artworkByID)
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
        AppStoragePaths.excludeFromBackup(cacheURL)
        pendingChanges = 0
    }

    private func trim() {
        let excess = insertionOrder.count - entryLimit
        guard excess > 0 else { return }
        for key in insertionOrder.prefix(excess) { colors.removeValue(forKey: key) }
        insertionOrder.removeFirst(excess)
        pendingChanges += excess
    }

    private func prepareArtwork(_ artworkByID: [String: Data]) throws -> [String: PreparedArtwork] {
        try loadPersistedColors()
        var preparedByData: [Data: PreparedArtwork] = [:]
        var results: [String: PreparedArtwork] = [:]
        for (id, data) in artworkByID {
            try Task.checkCancellation()
            if let existing = preparedByData[data] {
                results[id] = existing
                continue
            }
            let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let color = colors[key] ?? extract(data)
            let prepared = PreparedArtwork(key: key, color: color)
            preparedByData[data] = prepared
            results[id] = prepared
        }
        try Task.checkCancellation()
        return results
    }
}
