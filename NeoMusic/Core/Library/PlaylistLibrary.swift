import SwiftUI

@MainActor @Observable
final class PlaylistLibrary {
    var playlists: [LibraryPlaylistItem] {
        didSet {
            playlistIndexByID = nil
            recentAdditions = nil
        }
    }
    private(set) var folders: [PlaylistFolder]
    var placement: [String: String] = [:]
    private var nextOrder = 1000
    @ObservationIgnored private var playlistIndexByID: [String: Int]?
    @ObservationIgnored private var songEntriesByID: [String: [(playlistID: String, item: LibrarySongItem)]]?
    @ObservationIgnored private var recentAdditions: [String: (song: LibrarySongItem, addedAt: Date)]?
    var contents: [String: [LibrarySongItem]] = [:] {
        didSet {
            songEntriesByID = nil
            recentAdditions = nil
        }
    }
    private var songAddedAt: [String: Date] = [:] { didSet { recentAdditions = nil } }
    var downloadedSnapshotItems: [LibraryPlaylistItem] = []
    var downloadedContents: [String: [LibrarySongItem]] = [:]
    var downloadedOnlineAliases: [String: String] = [:]
    @ObservationIgnored var offlineSong: (@MainActor (String) -> LibrarySongItem?)?

    private let presentation = PlaylistLibraryPresentation()
    private(set) var recentMove: RecentMove? {
        get { presentation.recentMove }
        set { presentation.recentMove = newValue }
    }
    var pendingDeletion: LibraryPlaylistItem? {
        get { presentation.pendingDeletion }
        set { presentation.pendingDeletion = newValue }
    }
    var pendingMove: LibraryPlaylistItem? {
        get { presentation.pendingMove }
        set { presentation.pendingMove = newValue }
    }
    var pendingEdit: LibraryPlaylistItem? {
        get { presentation.pendingEdit }
        set { presentation.pendingEdit = newValue }
    }
    var pendingAddition: PendingAddition? {
        get { presentation.pendingAddition }
        set { presentation.pendingAddition = newValue }
    }

    @ObservationIgnored weak var accountWriter: (any AccountPlaylistWriting)?
    @ObservationIgnored var localTrackForPlaylist: ((String) -> LibrarySongItem?)?
    @ObservationIgnored var showsOfflineTracks: (() -> Bool)?
    @ObservationIgnored var completeAccountOrder: ((String) -> [String]?)?
    @ObservationIgnored var loadOnlinePlaylist: (@MainActor (String) async -> Void)?
    @ObservationIgnored var loadMoreOnlinePlaylist: (@MainActor (String) async -> Void)?
    @ObservationIgnored var completeOnlinePlaylist: (@MainActor (String) async -> Bool)?
    @ObservationIgnored var unsubscribeOnlinePlaylist: (@MainActor (String) -> Void)?
    @ObservationIgnored var removeDownloadedPlaylist: (@MainActor (Int64) -> Void)?
    var receivedPlaylistDetails: Set<String> = []
    var onlineHasMore: Set<String> = []
    var onlineTrackCounts: [String: Int] = [:]
    var loadedOnlinePlaylistIDs: Set<String> = []
    var loadingPlaylistIDs: Set<String> = []
    var onlineErrors: [String: String] = [:]
    var onlineOwnerID: String?
    @ObservationIgnored var restoredOnlineOwnerID: String?
    @ObservationIgnored var savedOnlineSongs: [String: PlaybackSongSnapshot] = [:]
    @ObservationIgnored var restoredMetadataNeedsSave = false
    @ObservationIgnored var restoredMetadataRevision = 0
    struct OnlinePreference: Codable, Sendable, Equatable {
        var favorite: Bool
        var pinned: Bool
        var folder: String?
        var firstSeen: Date?
        var lastPlayed: Date?
        var retained: RetainedOnlinePlaylist? = nil
        var localTracks: [PlaylistLocalTrack]? = nil
    }
    struct RetainedOnlinePlaylist: Codable, Sendable, Equatable {
        var title: String
        var subtitle: String?
        var artworkFile: URL?
        var songIDs: [String]
    }
    struct DownloadedPreference: Codable, Sendable, Equatable {
        var isFavorite = false
        var isPinned = false
    }
    private var downloadedPreferences: [String: DownloadedPreference] = [:]

    var onlinePreferences: [String: OnlinePreference] = [:]
    @ObservationIgnored var preferencesByOwner: [String: [String: OnlinePreference]] = [:]
    @ObservationIgnored var onlinePreferenceReadFailures: [String: String] = [:]
    @ObservationIgnored var removedOnlineLocalSongIDs: [String: Set<String>] = [:]

    func updateArtwork(songs: [String: LibrarySongItem], playlists artwork: [String: Artwork] = [:]) {
        if !artwork.isEmpty {
            for index in playlists.indices {
                if let cover = artwork[playlists[index].id], cover != playlists[index].artwork {
                    playlists[index].$artwork.update(cover)
                }
            }
        }
        guard !songs.isEmpty else { return }
        let entries = indexedSongEntries()
        var playlistsByID: [String: LibraryPlaylistItem]?
        var changedLocalContent = false
        for (songID, songReplacement) in songs {
            guard let targets = entries[songID], !targets.isEmpty else { continue }
            let offline = offlineSong?(songID)
            var resolvedOffline: LibrarySongItem?
            if let offline {
                let file: URL?
                if let url = offline.artworkURL { file = url }
                else if case .file(let url) = offline.artwork { file = url }
                else { file = nil }
                if let file, file.isFileURL, FileManager.default.fileExists(atPath: file.path) {
                    resolvedOffline = offline
                }
            }
            let byID = playlistsByID ?? {
                let map = Dictionary(playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                playlistsByID = map
                return map
            }()
            let replacement = resolvedOffline ?? songReplacement
            for (id, item) in targets {
                let meta = byID[id]
                let isReadOnly = meta?.isReadOnly ?? false
                guard !item.isOnline || offline != nil || isReadOnly || item.onlineOwnerID == restoredOnlineOwnerID else { continue }
                if item.publishArtwork(from: replacement), meta?.isReadOnly == false, item.isOnline {
                    changedLocalContent = true
                }
            }
        }
        if changedLocalContent { markRestoredMetadataChanged() }
    }

    private func indexedSongEntries() -> [String: [(playlistID: String, item: LibrarySongItem)]] {
        if let songEntriesByID { return songEntriesByID }
        var index: [String: [(playlistID: String, item: LibrarySongItem)]] = [:]
        for (playlistID, items) in contents {
            for item in items {
                index[item.id, default: []].append((playlistID, item))
            }
        }
        songEntriesByID = index
        return index
    }

    var onlineStatus: String?
    var isRefreshingOnline = false
    @ObservationIgnored var retryOnline: (@MainActor () async -> Void)?

    init(playlists: [LibraryPlaylistItem], folders: [PlaylistFolder] = []) {
        self.playlists = playlists
        self.folders = folders
    }

    var persistenceURL: URL?
    private(set) var persistenceLocation: URL?
    private var loadingPersistence = false
    private var localPlaylistReadError: String?
    private(set) var persistenceError: String?
    @ObservationIgnored private let persistenceQueue = BackgroundTaskPersistenceQueue()
    @ObservationIgnored private var needsLocalSnapshot = false
    @ObservationIgnored private var pendingWrites: [URL: PendingWrite] = [:]
    @ObservationIgnored var persistenceFailures: [URL: String] = [:]
    @ObservationIgnored private var savedArtwork: [String: (image: Image, data: Data)] = [:]

    private struct PendingWrite {
        let metadataRevision: Int
        let failureMessage: String
        let save: @Sendable (URL) async throws -> Void
    }

    struct SavedPlaylist: Codable, Sendable {
        let id: String
        let title: String
        let description: String
        let showsOnProfile: Bool
        let isFavorite: Bool
        let isPinned: Bool
        let isSystem: Bool
        let addedOrder: Int
        let lastPlayedOrder: Int
        let updatedOrder: Int
        let artworkData: Data?
        var addedAt: Date? = nil
        var lastPlayedAt: Date? = nil
        var updatedAt: Date? = nil
        let songs: [String]
    }
    struct Snapshot: Codable, Sendable {
        let playlists: [SavedPlaylist]
        let folders: [PlaylistFolder]
        let placement: [String: String]
        let nextOrder: Int
        var onlineSongs: [String: PlaybackSongSnapshot]? = nil
        var songAddedAt: [String: Date]? = nil
        var downloadedPreferences: [String: DownloadedPreference]? = nil
    }

    static func firstSongLookup(_ songs: [LibrarySongItem]) -> @MainActor (String) -> LibrarySongItem? {
        var songsByID: [String: LibrarySongItem]?
        return { id in
            if songsByID == nil {
                songsByID = Dictionary(songs.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
            return songsByID?[id]
        }
    }

    @discardableResult
    func configurePersistence(url: URL, songs: [LibrarySongItem], restoredState: Result<Snapshot?, Error>? = nil) -> Bool {
        configurePersistence(url: url, songForID: Self.firstSongLookup(songs), restoredState: restoredState)
    }

    @discardableResult
    func configurePersistence(url: URL, songForID: @MainActor (String) -> LibrarySongItem?,
                              restoredState: Result<Snapshot?, Error>? = nil) -> Bool {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        return withTransaction(transaction) {
            guard persistenceURL == nil else { return true }
            if persistenceLocation == nil {
                preferencesByOwner.removeAll()
                if !onlinePreferences.isEmpty { onlinePreferences = [:] }
            }
            persistenceLocation = url
            loadingPersistence = true
            defer { loadingPersistence = false }
            do {
                let snapshot: Snapshot?
                if let restoredState { snapshot = try restoredState.get() }
                else { snapshot = try AtomicJSONStore.read(Snapshot.self, from: url) }
                var hadDuplicateFolders = false
                if let saved = snapshot {
                    let onlineItems = playlists.filter { $0.sourceOwnerID != nil }
                    let onlineIDs = Set(onlineItems.map(\.id))
                    let onlineContents = contents.filter { onlineIDs.contains($0.key) }
                    var restoredArtwork: [String: (image: Image, data: Data)] = [:]
                    playlists = saved.playlists.map { item in
                        let artwork: Artwork
                        if let data = item.artworkData, let uiImage = UIImage(data: data) {
                            let image = Image(uiImage: uiImage)
                            restoredArtwork[item.id] = (image, data)
                            artwork = .image(image)
                        } else { artwork = item.isSystem ? .favorites : .playlist }
                        return LibraryPlaylistItem(id: item.id, title: item.title, artwork: artwork,
                            description: item.description, showsOnProfile: item.showsOnProfile,
                            isFavorite: item.isFavorite, isPinned: item.isPinned, isSystem: item.isSystem,
                            addedOrder: item.addedOrder, lastPlayedOrder: item.lastPlayedOrder, updatedOrder: item.updatedOrder, addedAt: item.addedAt, lastPlayedAt: item.lastPlayedAt, updatedAt: item.updatedAt)
                    }
                    var folderIDs = Set<String>()
                    folders = saved.folders.filter { folderIDs.insert($0.id).inserted }
                    hadDuplicateFolders = folders.count != saved.folders.count
                    placement = saved.placement
                    nextOrder = saved.nextOrder
                    songAddedAt = saved.songAddedAt ?? [:]
                    downloadedPreferences = saved.downloadedPreferences ?? [:]
                    downloadedSnapshotItems = downloadedSnapshotItems.map(applyingDownloadedPreference)
                    let referencedIDs = Set(saved.playlists.flatMap(\.songs))
                    savedOnlineSongs = (saved.onlineSongs ?? [:]).filter {
                        referencedIDs.contains($0.key) && $0.key == $0.value.id && $0.value.onlineOwnerID != nil
                    }
                    contents = Dictionary(saved.playlists.map { item in
                        (item.id, item.songs.map { id in
                            if let offline = offlineSong?(id) { return offline }
                            let matched = songForID(id)
                            let song = matched ?? LibrarySongItem.unavailable(id)
                            guard song.isOnline else { return song }
                            guard song.onlineOwnerID == restoredOnlineOwnerID else { return LibrarySongItem.unavailable(id) }
                            return matched ?? savedOnlineSongs[id]?.song ?? song
                        })
                    }, uniquingKeysWith: { first, _ in first })
                    playlists.append(contentsOf: onlineItems)
                    for (id, songs) in onlineContents { contents[id] = songs }
                    for item in onlineItems {
                        if let folder = onlinePreferences[item.id]?.folder, folders.contains(where: { $0.id == folder }) {
                            placement[item.id] = folder
                        }
                    }
                    savedArtwork = restoredArtwork
                }
                publishDownloadedPlaylists(onto: playlists.filter { !$0.isDownloadedSnapshot })
                guard !hadDuplicateFolders else { throw CocoaError(.fileReadCorruptFile) }
                persistenceURL = url
                localPlaylistReadError = nil
                retryOnlinePreferences()
                updatePersistenceError()
                return true
            } catch {
                AppLogger.failure(AppLogger.library, "playlist.snapshot.restore", error: error)
                localPlaylistReadError = "无法读取播放列表：\(error.localizedDescription)"
                retryOnlinePreferences()
                updatePersistenceError()
                return false
            }
        }
    }

    func reconcileSongs(_ songs: [LibrarySongItem], failedIDs: Set<String> = [], failedDirectories: [String] = [],
                        checkingLocalIDs: Set<String>? = nil) {
        reconcileSongs(songForID: Self.firstSongLookup(songs), failedIDs: failedIDs,
                       failedDirectories: failedDirectories, checkingLocalIDs: checkingLocalIDs)
    }

    func reconcileSongs(songForID: @MainActor (String) -> LibrarySongItem?, failedIDs: Set<String> = [],
                        failedDirectories: [String] = [], checkingLocalIDs: Set<String>? = nil) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            var referencesChanged = false
            for id in contents.keys {
                let previous = contents[id, default: []]
                let updated = previous.compactMap { song in
                    if let offline = offlineSong?(song.id) { return offline }
                    if song.isOnline {
                        guard song.onlineOwnerID == restoredOnlineOwnerID else { return LibrarySongItem.unavailable(song.id) }
                        return songForID(song.id) ?? song
                    }
                    let outsideScan = checkingLocalIDs?.contains(song.id) == false
                    return songForID(song.id) ?? (outsideScan || failedIDs.contains(song.id) || failedDirectories.contains {
                        $0.isEmpty || song.id.hasPrefix($0 + "/")
                    } ? song : nil)
                }
                if !referencesChanged {
                    referencesChanged = previous.count != updated.count
                        || previous.indices.contains { previous[$0].id != updated[$0].id }
                }
                if updated != previous { contents[id] = updated }
            }
            if referencesChanged { persist() }
        }
    }

    func persist() {
        guard !loadingPersistence else { return }
        saveOnlinePreferences()
        guard persistenceURL != nil else { return }
        markRestoredMetadataChanged()
        needsLocalSnapshot = true
        startPersistence()
    }

    private func saveLocalSnapshot(to url: URL) {
        captureReferencedOnlineSongs()
        var nextArtwork: [String: (image: Image, data: Data)] = [:]
        let items = playlists.filter { !$0.isReadOnly }.map { item -> SavedPlaylist in
            let data: Data?
            if case .image(let image) = item.artwork {
                if let cached = savedArtwork[item.id], cached.image == image {
                    data = cached.data
                } else {
                    let renderer = ImageRenderer(content: image.resizable().scaledToFill().frame(width: 512, height: 512).clipped())
                    data = renderer.uiImage?.pngData()
                }
                if let data { nextArtwork[item.id] = (image, data) }
            } else { data = nil }
            return SavedPlaylist(id: item.id, title: item.title, description: item.description,
                showsOnProfile: item.showsOnProfile, isFavorite: item.isFavorite, isPinned: item.isPinned,
                isSystem: item.isSystem, addedOrder: item.addedOrder, lastPlayedOrder: item.lastPlayedOrder,
                updatedOrder: item.updatedOrder, artworkData: data, addedAt: item.addedAt, lastPlayedAt: item.lastPlayedAt, updatedAt: item.updatedAt, songs: contents[item.id, default: []].map(\.id))
        }
        let presentSongs = Set(items.flatMap(\.songs))
        let localPlaylistIDs = Set(items.map(\.id))
        let snapshot = Snapshot(playlists: items, folders: folders, placement: placement.filter { localPlaylistIDs.contains($0.key) },
                                nextOrder: nextOrder, onlineSongs: savedOnlineSongs,
                                songAddedAt: songAddedAt.filter { presentSongs.contains($0.key) },
                                downloadedPreferences: downloadedPreferences.isEmpty ? nil : downloadedPreferences)
        savedArtwork = nextArtwork
        enqueuePersistence(snapshot, to: url, failureMessage: "无法保存播放列表")
    }

    func enqueuePersistence<Value: Encodable & Sendable>(_ value: Value, to url: URL, failureMessage: String) {
        pendingWrites[url] = PendingWrite(metadataRevision: restoredMetadataRevision, failureMessage: failureMessage) {
            try await AtomicJSONStore.writeInBackground(value, to: $0)
        }
        startPersistence()
    }

    private func startPersistence() {
        persistenceQueue.startIfIdle { [self] in
            while needsLocalSnapshot || !pendingWrites.isEmpty {
                if needsLocalSnapshot, let url = persistenceURL {
                    needsLocalSnapshot = false
                    saveLocalSnapshot(to: url)
                }
                guard let url = pendingWrites.keys.min(by: { $0.path < $1.path }),
                      let write = pendingWrites.removeValue(forKey: url) else { break }
                do {
                    try await write.save(url)
                    persistenceFailures[url] = nil
                    if url == persistenceURL, write.metadataRevision == restoredMetadataRevision {
                        restoredMetadataNeedsSave = false
                    }
                } catch {
                    AppLogger.failure(AppLogger.library, "playlist.snapshot.write", error: error)
                    persistenceFailures[url] = "\(write.failureMessage)：\(error.localizedDescription)"
                }
                updatePersistenceError()
            }
        }
    }

    func updatePersistenceError() {
        let localWriteError = persistenceLocation.flatMap { persistenceFailures[$0] }
        let onlineReadError = onlineOwnerID.flatMap { onlinePreferenceReadFailures[$0] }
        let onlineWriteError = onlinePreferencesURL.flatMap { persistenceFailures[$0] }
        let error = localPlaylistReadError ?? localWriteError ?? onlineReadError ?? onlineWriteError
        if persistenceError != error { persistenceError = error }
    }

    func flushPersistence() async {
        await persistenceQueue.flush()
    }

    func saveForBackground() {
        persistenceQueue.saveInBackground(named: "Save playlists") {
            persistRestoredMetadata()
        }
    }

    private func indexOfPlaylist(_ id: String) -> Int? {
        let items = playlists
        if items.count <= 1 {
            return items.first?.id == id ? 0 : nil
        }
        if playlistIndexByID == nil {
            playlistIndexByID = Dictionary(items.enumerated().lazy.map { ($0.element.id, $0.offset) },
                                           uniquingKeysWith: { first, _ in first })
        }
        return playlistIndexByID?[id]
    }

    func playlist(_ id: String) -> LibraryPlaylistItem? {
        if let index = indexOfPlaylist(id) { return playlists[index] }
        return downloadedSnapshotItems.first { $0.id == id }
    }
    func songs(in id: String) -> [LibrarySongItem] {
        let remote = contents[id] ?? []
        guard playlist(id)?.isAccountEditable == true, let local = onlinePreferences[id]?.localTracks, !local.isEmpty else { return remote }
        guard let full = completeAccountOrder?(id) else {
            return mergedSongs(remote, local: local, complete: true)
        }
        let lookup = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let offline = showsOfflineTracks?() == true
        let localIDs = Set(local.map(\.id))
        let order = PlaylistLocalTrack.merged(full, local: local)
        let end: Int
        if !offline, onlineHasMore.contains(id), let last = remote.last?.id, let index = order.firstIndex(of: last) {
            end = index + 1
        } else { end = order.count }
        return order.prefix(end).compactMap { id in
            if localIDs.contains(id) { return localTrackForPlaylist?(id) ?? .unavailable(id) }
            if offline, let downloaded = offlineSong?(id) { return downloaded }
            return lookup[id]
        }
    }

    func mergedSongs(_ remote: [LibrarySongItem], local: [PlaylistLocalTrack], complete: Bool) -> [LibrarySongItem] {
        let lookup = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return PlaylistLocalTrack.merged(remote.map(\.id), local: local, complete: complete).map {
            lookup[$0] ?? localTrackForPlaylist?($0) ?? .unavailable($0)
        }
    }

    func saveLocalTracks(_ tracks: [PlaylistLocalTrack], in id: String) async throws {
        guard let owner = onlineOwnerID, let item = playlist(id), item.isAccountEditable,
              item.sourceOwnerID == owner else { throw CancellationError() }
        guard let url = onlinePreferencesURL, canChangeOnlinePreferences else {
            throw NSError(domain: "Playlist", code: 1, userInfo: [
                NSLocalizedDescriptionKey: onlinePreferenceReadFailures[owner] ?? "无法保存播放列表整理"
            ])
        }
        let tracks = tracks.filter { removedOnlineLocalSongIDs[owner]?.contains($0.id) != true }
        saveOnlinePreferences()
        guard var preference = onlinePreferences[id] else { throw CocoaError(.fileWriteUnknown) }
        let previous = preference.localTracks
        preference.localTracks = tracks
        onlinePreferences[id] = preference
        saveOnlinePreferences(force: true)
        await persistenceQueue.flush()
        if let message = persistenceFailures[url] {
            if preferencesByOwner[owner]?[id]?.localTracks == tracks {
                preferencesByOwner[owner]?[id]?.localTracks = previous
            }
            if owner == onlineOwnerID, onlinePreferences[id]?.localTracks == tracks {
                onlinePreferences[id]?.localTracks = previous
            }
            throw NSError(domain: "Playlist", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func recentlyAddedSongs() -> [String: (song: LibrarySongItem, addedAt: Date)] {
        guard !songAddedAt.isEmpty else { return [:] }
        if let recentAdditions {
            access(keyPath: \.playlists)
            access(keyPath: \.contents)
            return recentAdditions
        }
        var songs: [String: (song: LibrarySongItem, addedAt: Date)] = [:]
        var hasNonSystemPlaylist = false
        for playlist in playlists where !playlist.isSystem {
            hasNonSystemPlaylist = true
            for song in contents[playlist.id, default: []] {
                if let date = songAddedAt[song.id] { songs[song.id] = (song, date) }
            }
        }
        if hasNonSystemPlaylist { recentAdditions = songs }
        return songs
    }

    func containedSong(_ id: String) -> LibrarySongItem? {
        indexedSongEntries()[id]?.first?.item
    }

    @discardableResult
    func addSongs(_ songs: [LibrarySongItem], to id: String) -> Int {
        guard canDelete(id) else { return 0 }
        var current = contents[id] ?? []
        var known = Set(current.map(\.id))
        let addedAt = Date()
        for song in songs where known.insert(song.id).inserted {
            current.append(song)
            songAddedAt[song.id] = addedAt
        }
        let added = current.count - contents[id, default: []].count
        guard added > 0 else { return 0 }
        contents[id] = current
        markUpdated(id)
        persist()
        return added
    }

    func displayArtwork(of playlist: LibraryPlaylistItem) -> Artwork {
        if case .playlist = playlist.artwork, let first = contents[playlist.id]?.first { return first.artwork }
        return playlist.artwork
    }

    func removeSongsEverywhere(_ songIDs: Set<String>, removingLocalAnchors localIDs: Set<String> = []) {
        guard !songIDs.isEmpty else { return }
        if !localIDs.isEmpty { removeOnlineLocalTracks(localIDs) }
        guard localPlaylistReadError == nil else { return }
        var changed = false
        let readOnlyIDs = Set((playlists + downloadedSnapshotItems).filter(\.isReadOnly).map(\.id))
        for (id, songs) in contents where !readOnlyIDs.contains(id) {
            let remaining = songs.filter { !songIDs.contains($0.id) }
            guard remaining.count != songs.count else { continue }
            contents[id] = remaining
            changed = true
            markUpdated(id)
        }
        if changed { persist() }
    }

    func removeSong(_ songID: String, from id: String) {
        guard canDelete(id), contents[id]?.contains(where: { $0.id == songID }) == true else { return }
        contents[id]?.removeAll { $0.id == songID }
        markUpdated(id)
        persist()
    }

    func removeSong(at index: Int, from id: String, expectedSongIDs: [String]) -> Bool {
        guard canDelete(id), var tracks = contents[id], tracks.indices.contains(index),
              tracks.map(\.id) == expectedSongIDs else { return false }
        tracks.remove(at: index)
        contents[id] = tracks
        markUpdated(id)
        persist()
        return true
    }

    func renamePlaylist(_ id: String, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, canDelete(id), let index = indexOfPlaylist(id) else { return }
        playlists[index].title = title
        markUpdated(id)
        persist()
    }

    func savePlaylist(_ id: String, title: String, description: String, showsOnProfile: Bool,
                      artwork: Artwork, songs: [LibrarySongItem]) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canDelete(id), let index = indexOfPlaylist(id) else { return }
        playlists[index].title = name
        playlists[index].description = description
        playlists[index].showsOnProfile = showsOnProfile
        playlists[index].artwork = artwork
        let existingCounts = Dictionary(grouping: contents[id, default: []], by: \.id).mapValues(\.count)
        var acceptedCounts: [String: Int] = [:]
        contents[id] = songs.filter { song in
            let accepted = acceptedCounts[song.id, default: 0]
            guard accepted < max(1, existingCounts[song.id, default: 0]) else { return false }
            acceptedCounts[song.id] = accepted + 1
            return true
        }
        markUpdated(id)
        persist()
    }

    func reorderSongs(in id: String, fromOffsets offsets: IndexSet, toOffset destination: Int) {
        guard canDelete(id), var songs = contents[id],
              offsets.allSatisfy({ songs.indices.contains($0) }),
              (0...songs.count).contains(destination) else { return }
        songs.move(fromOffsets: offsets, toOffset: destination)
        contents[id] = songs
        markUpdated(id)
        persist()
    }

    func applyingDownloadedPreference(to item: LibraryPlaylistItem) -> LibraryPlaylistItem {
        guard let preference = downloadedPreferences[item.id] else { return item }
        var result = item
        result.isPinned = preference.isPinned
        result.isFavorite = preference.isFavorite
        return result
    }

    var pinnedPlaylists: [LibraryPlaylistItem] {
        let visible = playlists.filter(\.isPinned)
        let ids = Set(visible.map(\.id))
        return visible + downloadedSnapshotItems.filter { $0.isPinned && !ids.contains($0.id) }
    }

    private func toggleDownloadedPreference(_ flag: WritableKeyPath<DownloadedPreference, Bool>, for id: String) -> Bool {
        guard case .downloaded = PlaylistRouteIdentity(id),
              let snapshotIndex = downloadedSnapshotItems.firstIndex(where: { $0.id == id }) else { return false }
        guard localPlaylistReadError == nil else { return true }
        var preference = downloadedPreferences[id] ?? DownloadedPreference(
            isFavorite: downloadedSnapshotItems[snapshotIndex].isFavorite,
            isPinned: downloadedSnapshotItems[snapshotIndex].isPinned
        )
        preference[keyPath: flag].toggle()
        downloadedPreferences[id] = preference
        let snapshot = applyingDownloadedPreference(to: downloadedSnapshotItems[snapshotIndex])
        downloadedSnapshotItems[snapshotIndex] = snapshot
        if let index = indexOfPlaylist(id), playlists[index].isDownloadedSnapshot {
            playlists[index] = snapshot
        }
        persist()
        return true
    }

    func toggleFavorite(_ id: String) {
        if toggleDownloadedPreference(\.isFavorite, for: id) { return }
        guard let index = indexOfPlaylist(id), !playlists[index].isSystem,
              canChangePreferences(for: playlists[index]) else { return }
        playlists[index].isFavorite.toggle()
        persist()
    }

    func togglePin(_ id: String) {
        if toggleDownloadedPreference(\.isPinned, for: id) { return }
        guard let index = indexOfPlaylist(id),
              canChangePreferences(for: playlists[index]) else { return }
        playlists[index].isPinned.toggle()
        persist()
    }

    func markPlayed(_ id: String) {
        guard let index = indexOfPlaylist(id),
              canChangePreferences(for: playlists[index]) else { return }
        playlists[index].lastPlayedAt = Date()
        nextOrder += 1
        playlists[index].lastPlayedOrder = nextOrder
        if playlists[index].sourceOwnerID != nil { saveOnlinePreferences() }
        else { persist() }
    }

    private func markUpdated(_ id: String) {
        guard let index = indexOfPlaylist(id) else { return }
        nextOrder += 1
        playlists[index].updatedOrder = nextOrder
        playlists[index].updatedAt = Date()
    }

    func folder(_ id: String) -> PlaylistFolder? { folders.first { $0.id == id } }
    func folders(in parentID: String?) -> [PlaylistFolder] { folders.filter { $0.parentID == parentID } }
    func playlists(in folderID: String?) -> [LibraryPlaylistItem] { playlists.filter { placement[$0.id] == folderID } }
    func folderID(of playlistID: String) -> String? { placement[playlistID] }

    func playlistCount(in folderID: String) -> Int {
        var count = 0
        for item in playlists where placement[item.id] == folderID { count += 1 }
        return count
    }

    @discardableResult
    func createPlaylist(named name: String, artwork: Artwork, in folderID: String?) -> LibraryPlaylistItem? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, localPlaylistReadError == nil else { return nil }
        nextOrder += 1
        let playlist = LibraryPlaylistItem(id: UUID().uuidString, title: title, artwork: artwork,
                                          addedOrder: nextOrder, updatedOrder: nextOrder, addedAt: Date(), updatedAt: Date())
        playlists.append(playlist)
        placement[playlist.id] = folderID
        persist()
        return playlist
    }

    @discardableResult
    func createFolder(named name: String, in parentID: String?) -> PlaylistFolder {
        guard localPlaylistReadError == nil else {
            return PlaylistFolder(id: "", name: name, parentID: parentID, addedOrder: nextOrder)
        }
        nextOrder += 1
        let folder = PlaylistFolder(id: UUID().uuidString, name: name, parentID: parentID, addedOrder: nextOrder)
        folders.append(folder)
        persist()
        return folder
    }

    func move(playlistID: String, to folderID: String?) {
        guard localPlaylistReadError == nil, let item = playlist(playlistID), canChangePreferences(for: item),
              placement[playlistID] != folderID else { return }
        placement[playlistID] = folderID
        recentMove = folderID.map { RecentMove(folderID: $0) }
        persist()
    }

    func consumeRecentMove(_ move: RecentMove) -> PlaylistFolder? {
        guard recentMove == move else { return nil }
        recentMove = nil
        return folder(move.folderID)
    }

    func canDelete(_ playlistID: String) -> Bool {
        guard localPlaylistReadError == nil, let index = indexOfPlaylist(playlistID) else { return false }
        let item = playlists[index]
        return !item.isSystem && !item.isReadOnly
    }

    private func canChangePreferences(for item: LibraryPlaylistItem) -> Bool {
        if item.sourceOwnerID != nil { return item.sourceOwnerID == onlineOwnerID && canEditOnlinePreferences }
        return localPlaylistReadError == nil
    }

    func canUnsubscribe(_ playlistID: String) -> Bool {
        guard let index = indexOfPlaylist(playlistID) else { return false }
        return playlists[index].isSubscribed
    }

    /// 资料库里只剩下载记录的歌单（在线列表中已没有对应条目）。
    func canDeleteDownloaded(_ playlistID: String) -> Bool {
        guard removeDownloadedPlaylist != nil, let index = indexOfPlaylist(playlistID) else { return false }
        return playlists[index].isDownloadedSnapshot
    }

    private func deleteDownloaded(_ id: String) {
        guard canDeleteDownloaded(id), case .downloaded(let number) = PlaylistRouteIdentity(id) else { return }
        downloadedSnapshotItems.removeAll { $0.id == id }
        downloadedContents[id] = nil
        downloadedOnlineAliases[id] = nil
        downloadedPreferences[id] = nil
        playlists.removeAll { $0.id == id }
        placement[id] = nil
        contents[id] = nil
        persist()
        removeDownloadedPlaylist?(number)
    }

    func deletePlaylist(_ id: String) {
        if canDeleteDownloaded(id) {
            deleteDownloaded(id)
            return
        }
        if playlist(id)?.isSubscribed == true {
            unsubscribeOnlinePlaylist?(id)
            return
        }
        guard canDelete(id) else { return }
        playlists.removeAll { $0.id == id }
        placement[id] = nil
        contents[id] = nil
        persist()
    }

    func deleteFolder(_ id: String) {
        guard localPlaylistReadError == nil else { return }
        let parentByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parentID) })
        var removed: Set<String> = []
        for folder in folders {
            var current: String? = folder.id
            while let value = current {
                if value == id {
                    removed.insert(folder.id)
                    break
                }
                current = parentByID[value] ?? nil
            }
        }
        let contained = Set(placement.filter { removed.contains($0.value) }.map(\.key))
        playlists.removeAll { contained.contains($0.id) && !$0.isSystem && !$0.isReadOnly }
        let remainingIDs = Set(playlists.map(\.id))
        for playlistID in contained {
            placement[playlistID] = nil
            if !remainingIDs.contains(playlistID) { contents[playlistID] = nil }
        }
        folders.removeAll { removed.contains($0.id) }
        persist()
    }

    func renameFolder(_ id: String, to name: String) {
        guard localPlaylistReadError == nil, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = name
        persist()
    }

    func move(folderID: String, to parentID: String?) {
        guard localPlaylistReadError == nil,
              let index = folders.firstIndex(where: { $0.id == folderID }),
              !(parentID.map { isDescendant($0, of: folderID) } ?? false) else { return }
        folders[index].parentID = parentID
        persist()
    }

    func isDescendant(_ id: String, of ancestorID: String) -> Bool {
        var current: String? = id
        while let value = current {
            if value == ancestorID { return true }
            current = folder(value)?.parentID
        }
        return false
    }
}

extension PlaylistLibrary: FrontAMPlaylistSource {
    func canCollectPreview(_ item: LibraryPlaylistItem) -> Bool { item.offersCollection }
}

extension LibraryPlaylistItem {
    var offersCollection: Bool { id.hasPrefix("home:playlist:") && sourceOwnerID != nil && !isSubscribed }
}
