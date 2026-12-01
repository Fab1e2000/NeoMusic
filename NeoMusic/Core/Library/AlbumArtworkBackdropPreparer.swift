import FrontAMCore
import Foundation
import CryptoKit

actor AlbumArtworkBackdropPreparer {
    static let shared = AlbumArtworkBackdropPreparer(cacheURL: AppStoragePaths.artworkBackdrops)
    static let cacheVersion = 2
    private struct Snapshot: Codable {
        let version: Int
        let colors: [String: AlbumArtworkBackdrop?]
    }
    struct PreparedArtwork: Sendable {
        let key: String
        let color: AlbumArtworkBackdrop?
    }
    private var cached: [String: AlbumArtworkBackdrop?] = [:]
    private var persisted: [String: AlbumArtworkBackdrop?] = [:]
    private var loaded = false
    private let cacheURL: URL?
    private let extract: @Sendable (Data) -> AlbumArtworkBackdrop?

    init(cacheURL: URL? = nil,
         extract: @escaping @Sendable (Data) -> AlbumArtworkBackdrop? = { AlbumArtworkBackdrop.extract(from: $0) }) {
        self.cacheURL = cacheURL
        self.extract = extract
    }

    private func loadPersistedColors() throws {
        try Task.checkCancellation()
        if !loaded {
            if let cacheURL, let snapshot = try? AtomicJSONStore.read(Snapshot.self, from: cacheURL),
               snapshot.version == Self.cacheVersion {
                persisted = snapshot.colors
            }
            loaded = true
        }
    }

    func cachedColors(for keys: Set<String>) throws -> [String: AlbumArtworkBackdrop?] {
        try loadPersistedColors()
        if persisted.count < keys.count { return persisted.filter { keys.contains($0.key) } }
        return keys.reduce(into: [:]) { result, key in
            if let color = persisted[key] { result.updateValue(color, forKey: key) }
        }
    }

    func prepare(_ artworkByID: [String: Data]) throws -> [String: AlbumArtworkBackdrop] {
        try loadPersistedColors()
        return try prepare(artworkByID, retaining: [:]).compactMapValues(\.color)
    }

    func prepareAdditionalArtwork(_ artworkByID: [String: Data]) throws -> [String: AlbumArtworkBackdrop] {
        try prepareAdditionalContent(artworkByID).compactMapValues(\.color)
    }

    func prepareAdditionalContent(_ artworkByID: [String: Data]) throws -> [String: PreparedArtwork] {
        try loadPersistedColors()
        return try prepare(artworkByID, retaining: persisted)
    }

    private func prepare(_ artworkByID: [String: Data], retaining colors: [String: AlbumArtworkBackdrop?]) throws -> [String: PreparedArtwork] {
        var preparedByData: [Data: PreparedArtwork] = [:]
        var nextCache: [String: AlbumArtworkBackdrop?] = [:]
        var nextPersisted = colors
        var results: [String: PreparedArtwork] = [:]
        for (id, data) in artworkByID {
            try Task.checkCancellation()
            let prepared: PreparedArtwork
            if let existing = preparedByData[data] {
                prepared = existing
            } else {
                let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                let color = cached[key] ?? (persisted[key] ?? extract(data))
                prepared = PreparedArtwork(key: key, color: color)
                preparedByData[data] = prepared
            }
            try Task.checkCancellation()
            nextCache.updateValue(prepared.color, forKey: prepared.key)
            nextPersisted.updateValue(prepared.color, forKey: prepared.key)
            results[id] = prepared
        }
        try Task.checkCancellation()
        if let cacheURL, nextPersisted != persisted {
            if (try? AtomicJSONStore.write(Snapshot(version: Self.cacheVersion, colors: nextPersisted), to: cacheURL)) != nil {
                AppStoragePaths.excludeFromBackup(cacheURL)
                persisted = nextPersisted
            }
        }
        if cacheURL == nil { persisted = nextPersisted }
        cached = nextCache
        return results
    }
}
