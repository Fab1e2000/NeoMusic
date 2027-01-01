import Foundation

struct PlaybackCollectionReference: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case favorites, localAlbum, onlineAlbum, localPlaylist, onlinePlaylist, daily }
    let kind: Kind
    let id: String
    let ownerID: String?
    let title: String
}

struct PlaybackQueueContinuation: Codable, Equatable, Sendable {
    let id: UUID
    let ownerID: String

    enum Kind: String, Codable {
        case recommendations
        case similarArtistRoaming
        case similarSongRoaming
    }
    let kind: Kind?
    let sourceIDs: [Int64]?
    // Home heart stations and pre-picker queues use the original heart service.
    let autoplayMode: AutoplayMode?

    var isRoaming: Bool {
        switch kind {
        case nil, .similarArtistRoaming, .similarSongRoaming: true
        case .recommendations: false
        }
    }

    init(ownerID: String, id: UUID = UUID(), kind: Kind? = nil, sourceIDs: [Int64]? = nil,
         autoplayMode: AutoplayMode? = nil) {
        self.autoplayMode = autoplayMode
        self.kind = kind
        self.id = id
        self.ownerID = ownerID
        self.sourceIDs = sourceIDs
    }
}

struct PlaybackSongSnapshot: Codable, Sendable {
    struct Artist: Codable, Sendable {
        let id: String
        let name: String
    }
    let id: String
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let trackNumber: Int
    let albumDirectory: String?
    let discNumber: Int
    let duration: Int
    let addedOrder: Int
    let isFavorite: Bool
    let favoriteAddedAt: Date?
    let isPinned: Bool
    let unavailabilityReason: String?
    var artworkURL: URL?
    let artworkBackdrop: AlbumArtworkBackdrop?
    let onlineAlbumID: Int64?
    let artistReferences: [Artist]

    var onlineOwnerID: String? {
        OnlineSongIdentity.snapshotOwnerID(id)
    }

    @MainActor init(_ song: LibrarySongItem) {
        id = song.id; title = song.title; artist = song.artist; album = song.album
        albumArtist = song.albumArtist; trackNumber = song.trackNumber
        albumDirectory = song.albumDirectory; discNumber = song.discNumber
        duration = song.duration; addedOrder = song.addedOrder
        isFavorite = song.isFavorite; favoriteAddedAt = song.favoriteAddedAt; isPinned = song.isPinned
        unavailabilityReason = song.unavailabilityReason
        let cover: URL?
        if case .file(let url) = song.artwork { cover = url }
        else { cover = song.artworkURL }
        artworkURL = cover?.isFileURL == true ? cover : nil
        artworkBackdrop = song.artworkBackdrop
        onlineAlbumID = song.onlineAlbumID
        artistReferences = song.artistReferences.map { Artist(id: $0.id, name: $0.name) }
    }

    @MainActor var song: LibrarySongItem {
        let cover = artworkURL.flatMap { $0.isFileURL ? $0 : nil }
        return LibrarySongItem(id: id, title: title, artist: artist, album: album, albumArtist: albumArtist,
            trackNumber: trackNumber, artwork: cover.map(Artwork.file) ?? .missing,
            albumDirectory: albumDirectory, discNumber: discNumber, artworkURL: cover,
            artworkBackdrop: artworkBackdrop, duration: duration, isPinned: isPinned,
            addedOrder: addedOrder, isFavorite: isFavorite, favoriteAddedAt: favoriteAddedAt,
            unavailabilityReason: unavailabilityReason, onlineAlbumID: onlineAlbumID,
            artistReferences: artistReferences.map { LibraryArtistReference(id: $0.id, name: $0.name) })
    }
}

actor PlaybackQueuePersistence {
    private struct Progress: Codable {
        let snapshotID: UUID
        let entryID: UUID
        let index: Int
        let elapsed: Double
    }

    private struct SnapshotKey: Equatable {
        let url: URL
        let contentID: UUID
        let repeatMode: NowPlayingModel.RepeatMode
        let shuffled: Bool
        let source: String?
        let sourceOwnerID: String?
        let sourceIsLocal: Bool?
        let originalOrder: [UUID]?
        let userQueuedIDs: Set<UUID>?
        let suspendedCount: Int?
        let crossfade: Bool?
        let continuation: PlaybackQueueContinuation?
        let recommendations: Set<UUID>?
        let hasBatch: Bool?
    }

    private var written: (key: SnapshotKey, id: UUID)?

    nonisolated static func load(from url: URL) throws -> NowPlayingModel.SavedQueue? {
        guard var state = try AtomicJSONStore.read(NowPlayingModel.SavedQueue.self, from: url) else { return nil }
        if var songs = state.songs {
            let manager = FileManager.default
            var sanitized = false
            for index in songs.indices {
                if let cover = songs[index].artworkURL,
                   !cover.isFileURL || !manager.fileExists(atPath: cover.path) {
                    songs[index].artworkURL = nil
                    sanitized = true
                }
            }
            if sanitized { state.songs = songs }
        }
        if let id = state.snapshotID, let entries = state.entryIDs,
           let progress = try? AtomicJSONStore.read(Progress.self, from: url.appendingPathExtension("progress")),
           progress.snapshotID == id, entries.indices.contains(progress.index),
           entries[progress.index] == progress.entryID,
           progress.elapsed.isFinite, progress.elapsed >= 0 {
            state.index = progress.index
            state.elapsed = progress.elapsed
        }
        return state
    }

    func save(_ state: NowPlayingModel.SavedQueue, contentID: UUID, to url: URL) throws {
        let key = SnapshotKey(url: url, contentID: contentID, repeatMode: state.repeatMode,
                              shuffled: state.shuffled, source: state.source,
                              sourceOwnerID: state.sourceOwnerID, sourceIsLocal: state.sourceIsLocal,
                              originalOrder: state.originalOrder, userQueuedIDs: state.userQueuedIDs,
                              suspendedCount: state.suspendedCount, crossfade: state.crossfadeEnabled,
                              continuation: state.continuation, recommendations: state.recommendedEntries,
                              hasBatch: state.hasRecommendationBatch)
        if let written, written.key == key, let entries = state.entryIDs, entries.indices.contains(state.index) {
            let progress = Progress(snapshotID: written.id, entryID: entries[state.index], index: state.index, elapsed: state.elapsed)
            try AtomicJSONStore.write(progress, to: url.appendingPathExtension("progress"))
            return
        }

        let snapshotID = UUID()
        var snapshot = state
        snapshot.snapshotID = snapshotID
        try AtomicJSONStore.write(snapshot, to: url)
        written = (key, snapshotID)
    }
}
