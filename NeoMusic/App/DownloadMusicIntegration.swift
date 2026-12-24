import SwiftUI
import Observation

@MainActor
final class DownloadMusicIntegration {
    private let account: NeteaseAccount
    private let container: AppContainer
    private let runtimeOverride: LocalLibraryRuntime?
    private var runtime: LocalLibraryRuntime { runtimeOverride ?? container.runtime }
    private var byPath: [String: Int64] = [:]
    private var publishedLocalSourceIDs: [String: Int64] = [:]
    private struct Preparation {
        let id: UUID
        let songIDs: [Int64]?
        let task: Task<Void, Never>
    }
    private var resolving: [LibraryRoute: Preparation] = [:]
    private var publishing = false
    private var metadataTask: Task<Void, Never>?
    private var metadataGeneration = 0
    private var metadataInputRevision: UInt64 = 0
    private var metadataPlan: MetadataPlan?
    private var needsAvailabilityRefresh = true
    private var removesMissingFiles = false
    private var pendingMetadataPass = false
    private var availablePaths: [Int64: String] = [:]
    private var importingPaths: Set<String> = []
    private var stateAliases: [Int64: Set<String>] = [:]
    private var progressAliases: [Int64: Set<String>] = [:]
    private var progressIndex = ProgressIndex()
    private var pendingRemovedPaths: Set<String> = []
    private var activeDownloadRoutes: Set<LibraryRoute> = []
    private var activeDownloadPlaylistSongs: [LibraryRoute: Set<Int64>] = [:]
    private var activeDownloadSessionRevision: UUID?
    var requestLogin: (() -> Void)?

    convenience init(account: NeteaseAccount) {
        self.init(account: account, container: .shared)
    }

    init(account: NeteaseAccount, container: AppContainer, runtime: LocalLibraryRuntime? = nil) {
        self.account = account
        self.container = container
        runtimeOverride = runtime
        account.downloads?.resumeBackgroundSession = { [weak account] in
            await account?.restoreCachedContent()
            await account?.resumeRestoredDownloads()
        }
    }

    func connect(into bridge: inout OnlineBridge) {
        guard let store = account.downloads else { return }
        let container = container, runtime = runtime
        seedPublishedLocalSourceIDs(from: store.records)
        observePlaylists()
        store.onProgressChanged = { [weak self] in self?.publishProgress($0) }
        store.onFileCommitted = { [weak self, weak store] path in
            guard let self else { return }
            if let songID = store?.recordedSongID(at: path) {
                self.publishedLocalSourceIDs[path] = songID
            }
            self.importingPaths.insert(path)
            Task { @MainActor [weak self] in
                await runtime.importFile(path)
                guard let self else { return }
                self.importingPaths.remove(path)
                self.scheduleMetadataPublication(revalidateFiles: true)
            }
        }
        store.onChange = { [weak self, weak store] in
            guard let self, let store else { return }
            let downloads = self.container.downloads
            if downloads.storageRestoreError != store.storageRestoreError {
                downloads.storageRestoreError = store.storageRestoreError
            }
            self.publishStates()
        }
        container.downloads.storageRestoreError = store.storageRestoreError
        container.downloads.retryStorageRestore = { [weak self] in
            await self?.retryStorageRestore()
        }
        store.onRecordsRemoved = { [weak self, weak store] removed in
            guard let self else { return }
            self.metadataInputRevision &+= 1
            let paths = Set(removed.map(\.relativePath))
            for record in removed {
                self.publishedLocalSourceIDs[record.relativePath] = record.songID
            }
            self.pendingRemovedPaths.formUnion(paths)
            self.remapRemovedRecords(removed)
            var pathsChanged = false
            for record in removed {
                if self.availablePaths.removeValue(forKey: record.songID) != nil { pathsChanged = true }
            }
            self.runtime.purgeRemovedFiles(paths, forceCatalogRefresh: pathsChanged)
            for record in removed where self.byPath[record.relativePath] == record.songID {
                self.byPath.removeValue(forKey: record.relativePath)
            }
            if let store { self.pruneRetiredLocalSourceIDs(store: store) }
        }
        store.onRecordsChanged = { [weak self, weak store] in
            guard let self else { return }
            self.metadataInputRevision &+= 1
            if let store { self.seedPublishedLocalSourceIDs(from: store.records) }
            self.scheduleMetadataPublication(removeMissingFiles: true)
        }
        runtime.configureOfflineResolver { [weak self] id in
            guard let self, let songID = self.songID(id), let url = store.resource(songID: songID) else { return nil }
            return PlaybackResource(url: url, quality: store.records[songID]?.quality.rawValue, isDownloaded: true)
        }
        container.player.configureOfflineSongs(historySong: { [weak self] id, playedURL in
            guard let self, let songID = self.songID(id), let record = store.records[songID],
                  store.resource(songID: songID)?.standardizedFileURL == playedURL.standardizedFileURL else { return nil }
            return self.song(record, id: record.relativePath, isAvailable: true)
        }) { [weak self] in self?.offlineSong($0) }
        container.playlistLibrary.configureOfflineSongs { [weak self] in self?.offlineSong($0) }
        container.playlistLibrary.removeDownloadedPlaylist = { [weak store, toasts = container.toasts] id in
            guard let store else { return }
            Task {
                do { try await store.removeCollection(key: "playlist:\(id)") }
                catch { toasts.show(.error(error.localizedDescription)) }
            }
        }
        runtime.onLibraryPublished = { [weak self] in
            self?.scheduleMetadataPublication(removeMissingFiles: true)
        }
        container.songLibrary.downloadedFileID = { [weak self] id in
            guard let self else { return nil }
            if let songID = self.songID(id) { return self.availablePaths[songID] }
            guard let songID = Self.guestDownloadSongID(id) else { return nil }
            return self.availablePaths[songID]
        }
        container.catalog.downloadedOnlineSongID = { [weak self] id in
            guard let self else { return nil }
            if let songID = self.songID(id), store.records[songID] != nil { return songID }
            guard self.needsAvailabilityRefresh else { return nil }
            return store.recordedSongID(at: id)
        }
        bridge.favoriteDownloadedSongID = { [weak self, weak store] id in
            guard let self else { return nil }
            if let songID = self.publishedLocalSourceIDs[id] { return songID }
            if let songID = self.byPath[id] { return songID }
            return store?.recordedSongID(at: id)
        }
        container.songLibrary.downloadedFavoriteAction = { [weak self, weak container, toasts = container.toasts] song, liked in
            guard let self, let id = container?.catalog.downloadedOnlineSongID?(song.id),
                  song.onlineOwnerID == nil || song.onlineOwnerID == self.account.music?.userID.map(String.init) else { return false }
            guard let music = self.account.music, let owner = music.userID,
                  self.account.restoredPlaybackIdentity == .signedIn(String(owner)) else {
                if LibraryNetworkAccess.allowOnlineAction() { self.requestLogin?() }
                return true
            }
            let revision = music.sessionRevision
            OnlineFavoriteAction.perform(music: music, revision: revision, songID: id, liked: liked, toasts: toasts,
                beforeConfirmation: { await self.publishMetadataAsync() },
                isCurrent: { self.account.restoredPlaybackIdentity == .signedIn(String(owner)) })
            return true
        }
        bridge.resolveQueueDownload = { [weak self] song in
            guard let self else { return nil }
            guard let number = self.songID(song.id) ?? Self.guestDownloadSongID(song.id),
                  let record = store.records[number] else {
                return store.isMissingDownloadFile(at: song.id) ? nil : song
            }
            if store.resource(songID: number) != nil {
                return self.song(record, id: record.relativePath, isAvailable: true)
            }
            guard song.id == record.relativePath else { return song }
            if let owner = record.ownerID {
                return self.song(record, id: OnlineSongIdentity.format(owner: owner, song: number), isAvailable: false)
            }
            return nil
        }
        bridge.prepareSongForLibraryAction = { [weak self] song in
            guard let self else { return song }
            guard let id = self.songID(song.id) ?? Self.guestDownloadSongID(song.id),
                  let record = store.records[id] else {
                return store.isMissingDownloadFile(at: song.id) ? nil : song
            }
            if store.resource(songID: id) != nil {
                return self.song(record, id: record.relativePath, isAvailable: true)
            }
            return song.id == record.relativePath ? nil : song
        }
        bridge.collectionDownloads = CollectionDownloadHandling(
            download: { [weak self] route in self?.download(route) ?? false },
            remove: { [weak self, downloads = container.downloads] route in
                guard let self, let ids = self.removalIDs(route) else { return false }
                downloads.requestRemoval(ids.compactMap { store.records[$0].map { self.song($0, id: $0.relativePath) } })
                return true
            },
            downloadedState: { [weak self] route in
                guard let self else { return nil }
                guard let ids = self.downloadedStateIDs(route), !ids.isEmpty else {
                    if case .album(let id) = route, !CatalogRouteIdentity.isCatalogID(id) { return nil }
                    return self.collectionKey(route) == nil ? nil : false
                }
                return ids.allSatisfy { self.availablePaths[$0] != nil }
            },
            canDownload: { [weak self] route in
                self?.collectionKey(route) != nil || self?.localPlaylistIDs(route)?.isEmpty == false
            },
            canRemoveDownload: { [weak self] route in
                guard let self, let ids = self.removalIDs(route) else { return false }
                return ids.contains { self.availablePaths[$0] != nil }
            },
            stop: { [weak self] route in
                guard let self else { return }
                LibraryHaptics.impact()
                let preparation = self.resolving[route]
                preparation?.task.cancel()
                if let key = self.collectionKey(route) { Task { await store.stopCollection(key: key) } }
                else if let ids = preparation?.songIDs ?? self.localPlaylistIDs(route) {
                    Task { await store.stopSongSelection(songIDs: ids, forLocalPlaylist: true) }
                }
            }
        )
        let facade = container.downloads
        facade.downloadAction = { [weak self] songs in
            guard let self else { return }
            self.enqueue { try await store.enqueue(songIDs: songs.compactMap { self.songID($0.id) }) }
        }
        facade.stopAction = { [weak self] songs in
            guard let self else { return }
            Task { await store.stopSongSelection(songIDs: songs.compactMap { self.songID($0.id) }) }
        }
        facade.removeAction = { [weak self] songs in
            guard let self else { return }
            Task {
                let ids = songs.compactMap { self.songID($0.id) }
                do { try await store.remove(songIDs: ids) }
                catch { container.toasts.show(.error(error.localizedDescription)) }
            }
        }
        facade.isDownloadable = { [weak self] in self?.songID($0.id) != nil }
        facade.isRemovable = { [weak self] song in
            guard let self, let id = self.songID(song.id) else { return false }
            return self.availablePaths[id] != nil
        }
    }

    struct MetadataPlan: Sendable {
        let byPath: [String: Int64]
        let availableSongIDs: Set<Int64>
        let missingPaths: [String]
        let unavailableRecordIDs: [Int64]
        let albumGroups: [(albumID: Int64, firstRecord: NeteaseDownloadRecord)]
        let collectionPlaylists: [(id: String, collection: NeteaseDownloadCollection)]
    }

    func restore() async {
        await account.downloads?.restore()
        guard !Task.isCancelled else { return }
        await publishMetadataAsync()
    }

    private func retryStorageRestore() async {
        await restore()
        guard !Task.isCancelled, account.downloads?.isRestored == true else { return }
        await account.resumeRestoredDownloads()
    }

    func scheduleMetadataPublication(revalidateFiles: Bool = false, removeMissingFiles: Bool = false) {
        if revalidateFiles || removeMissingFiles {
            needsAvailabilityRefresh = true
            removesMissingFiles = removeMissingFiles || removesMissingFiles
        }
        pendingMetadataPass = true
        guard metadataTask == nil else { return }
        metadataGeneration &+= 1
        let generation = metadataGeneration
        metadataTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.metadataGeneration == generation else { return }
            await self.runOffMainMetadataPublicationLoop(generation: generation)
            if self.metadataGeneration == generation { self.metadataTask = nil }
        }
    }

    func publishMetadataAsync() async {
        scheduleMetadataPublication()
        await finishPendingMetadataPublication()
    }

    func finishPendingMetadataPublication() async {
        while let task = metadataTask, !Task.isCancelled {
            await task.value
        }
    }

    private func runOffMainMetadataPublicationLoop(generation: Int) async {
        while !Task.isCancelled, metadataGeneration == generation,
              (pendingMetadataPass || needsAvailabilityRefresh || removesMissingFiles || !pendingRemovedPaths.isEmpty || metadataPlan == nil) {
            pendingMetadataPass = false
            guard let store = account.downloads else { return }
            if needsAvailabilityRefresh || metadataPlan == nil {
                needsAvailabilityRefresh = false
                let snapshotRecords = store.records
                let snapshotCollections = store.collections
                let planRevision = metadataInputRevision
                let plan = await Self.prepareMetadataPlanInBackground(records: snapshotRecords, collections: snapshotCollections,
                                                                      musicDirectory: store.musicDirectory)
                guard !Task.isCancelled, metadataGeneration == generation else { return }
                guard planRevision == metadataInputRevision,
                      store.records == snapshotRecords,
                      store.collections == snapshotCollections else {
                    needsAvailabilityRefresh = true
                    pendingMetadataPass = true
                    continue
                }
                metadataPlan = plan
                store.reconcileFileAvailability(readyAvailableSongIDs(in: plan, store: store))
            }
            guard let plan = metadataPlan else { return }
            store.reconcileFileAvailability(readyAvailableSongIDs(in: plan, store: store))
            let shouldRemoveMissingFiles = removesMissingFiles
            removesMissingFiles = false
            var pathsToRemove = shouldRemoveMissingFiles ? plan.missingPaths : []
            if !pendingRemovedPaths.isEmpty {
                pathsToRemove.append(contentsOf: pendingRemovedPaths)
                pendingRemovedPaths.removeAll()
            }
            let uniquePathsToRemove = Array(Set(pathsToRemove)).sorted()
            applyMetadataPlan(plan, store: store, purgingLocalPaths: Set(uniquePathsToRemove))
            if !uniquePathsToRemove.isEmpty {
                let runtime = runtime, paths = uniquePathsToRemove
                let removal = Task { await runtime.removeMissingFiles(paths) }
                await removal.value
            }
        }
    }

    @concurrent private static func prepareMetadataPlanInBackground(records: [Int64: NeteaseDownloadRecord],
                                                                    collections: [String: NeteaseDownloadCollection],
                                                                    musicDirectory: URL) async -> MetadataPlan {
        prepareMetadataPlan(records: records, collections: collections, musicDirectory: musicDirectory)
    }

    nonisolated static func prepareMetadataPlan(records: [Int64: NeteaseDownloadRecord],
                                                collections: [String: NeteaseDownloadCollection],
                                                musicDirectory: URL) -> MetadataPlan {
        let root = musicDirectory.standardizedFileURL
        var byPath: [String: Int64] = [:]
        byPath.reserveCapacity(records.count)
        var availableSongIDs = Set<Int64>()
        availableSongIDs.reserveCapacity(records.count)
        var missingPaths: [String] = []
        var unavailableRecordIDs: [Int64] = []
        var albumsByID: [Int64: NeteaseDownloadRecord] = [:]

        for record in records.values {
            if Task.isCancelled { break }
            byPath[record.relativePath] = record.songID
            let path = record.relativePath
            guard let url = try? NeteaseDownloadStore.ownedFile(path, root: root) else {
                unavailableRecordIDs.append(record.songID)
                continue
            }
            if NeteaseDownloadStore.isRegularFile(url) {
                availableSongIDs.insert(record.songID)
                if let albumID = record.song.albumID, albumID > 0 {
                    let previous = albumsByID[albumID]
                    if previous == nil || previous.map({ ($0.downloadedAt, $0.songID) < (record.downloadedAt, record.songID) }) == true {
                        albumsByID[albumID] = record
                    }
                }
            } else {
                if !FileManager.default.fileExists(atPath: url.path) { missingPaths.append(path) }
                unavailableRecordIDs.append(record.songID)
            }
        }
        let albumGroups = albumsByID.keys.sorted().compactMap { id in
            albumsByID[id].map { (albumID: id, firstRecord: $0) }
        }
        let collectionPlaylists = collections.values
            .filter { $0.kind == .playlist }
            .sorted { $0.key < $1.key }
            .map { (id: PlaylistRouteIdentity.downloadedID($0.id), collection: $0) }

        return MetadataPlan(
            byPath: byPath,
            availableSongIDs: availableSongIDs,
            missingPaths: missingPaths,
            unavailableRecordIDs: unavailableRecordIDs,
            albumGroups: albumGroups,
            collectionPlaylists: collectionPlaylists
        )
    }

    private func readyAvailableSongIDs(in plan: MetadataPlan, store: NeteaseDownloadStore) -> Set<Int64> {
        guard !importingPaths.isEmpty else { return plan.availableSongIDs }
        return plan.availableSongIDs.filter { id in
            guard let path = store.records[id]?.relativePath, importingPaths.contains(path) else { return true }
            return container.songLibrary.song(id: path) != nil
        }
    }

    private func applyMetadataPlan(_ plan: MetadataPlan, store: NeteaseDownloadStore, purgingLocalPaths: Set<String> = []) {
        guard !publishing else { return }
        publishing = true
        defer { publishing = false }
        let readySongIDs = readyAvailableSongIDs(in: plan, store: store)
        byPath = plan.byPath
        seedPublishedLocalSourceIDs(from: store.records)
        let previousPaths = availablePaths
        availablePaths = Dictionary(uniqueKeysWithValues: readySongIDs.compactMap { id in
            store.records[id].map { (id, $0.relativePath) }
        })
        remapLocalReferences(ids: plan.unavailableRecordIDs)
        if !purgingLocalPaths.isEmpty {
            runtime.purgeRemovedFiles(purgingLocalPaths)
        }
        stateAliases = [:]
        for item in container.player.queue + container.allSongs {
            if let id = songID(item.id) { stateAliases[id, default: []].insert(item.id) }
        }
        var local: [String: LibrarySongItem] = [:]
        local.reserveCapacity(readySongIDs.count)
        for songID in readySongIDs {
            guard let record = store.records[songID] else { continue }
            local[record.relativePath] = song(record, id: record.relativePath, isAvailable: true)
        }
        let updatedAlbums = makeDownloadedAlbums(albumGroups: plan.albumGroups, localSongs: local)
        if container.catalog.downloadedAlbums != updatedAlbums {
            container.catalog.downloadedAlbums = updatedAlbums
        }
        var referenced: [String: LibrarySongItem] = [:]
        if let owner = account.music?.userID {
            referenced.reserveCapacity(store.records.count)
            for record in store.records.values {
                let id = "netease:\(owner):\(record.songID)"
                referenced[id] = song(record, id: id, isAvailable: plan.availableSongIDs.contains(record.songID))
            }
        }
        for queued in container.player.queue where queued.isOnline {
            guard let id = songID(queued.id), plan.availableSongIDs.contains(id),
                  let record = store.records[id] else { continue }
            referenced[queued.id] = song(record, id: queued.id, isAvailable: true)
        }
        let sortedReferenced = referenced.values.sorted { $0.id < $1.id }
        let previousCatalogRevision = container.songLibrary.catalogRevision
        container.songLibrary.applyBatch(
            localMetadata: local,
            externalSongs: sortedReferenced,
            externalSource: "downloads",
            forceCatalogRefresh: previousPaths != availablePaths
        )
        var items: [LibraryPlaylistItem] = []
        var contents: [String: [LibrarySongItem]] = [:]
        var aliases: [String: String] = [:]
        items.reserveCapacity(plan.collectionPlaylists.count)
        contents.reserveCapacity(plan.collectionPlaylists.count)
        for entry in plan.collectionPlaylists {
            let collection = entry.collection
            let id = entry.id
            let songs = collection.orderedSongIDs.map { value -> LibrarySongItem in
                let owner = collection.ownerID
                let identity = "netease:\(owner):\(value)"
                stateAliases[value, default: []].insert(identity)
                guard let record = store.records[value] else { return .unavailable(identity) }
                return song(record, id: identity, isAvailable: plan.availableSongIDs.contains(value))
            }
            let category = account.home?.officialPlaylistCategory(id: collection.id)
            let title = NeteasePlaylistTitle.display(collection.title, creator: collection.artist, category: category)
            let cover = RadarPlaylistTheme.match(title: collection.title, creator: collection.artist, category: category)
                .map(RadarPlaylistArtworkStore.cardArtwork(for:))
                ?? songs.first?.artwork ?? .playlist
            var item = LibraryPlaylistItem(id: id, title: title, artwork: cover, subtitle: NeteaseBrandText.display(collection.artist))
            item.isDownloadedSnapshot = true
            items.append(container.playlistLibrary.applyingDownloadedPreference(to: item)); contents[id] = songs
            if let owner = account.music?.userID, owner == collection.ownerID {
                if account.music?.playlists.first(where: \.isFavorites)?.id == collection.id {
                    aliases[id] = "favorites"
                } else {
                    aliases[id] = "netease-playlist:\(owner):\(collection.id)"
                }
            }
        }
        container.playlistLibrary.replaceDownloadedPlaylists(items: items, songs: contents, onlineAliases: aliases)
        publishStates()
        container.playlistLibrary.reconcileOfflineAvailability()
        if container.songLibrary.catalogRevision != previousCatalogRevision {
            container.player.reconcileAvailability(songForID: container.runtime.visibleSong(id:))
        } else {
            container.player.reconcileOfflineAvailability()
        }
        pruneRetiredLocalSourceIDs(store: store)
    }

    private func seedPublishedLocalSourceIDs(from records: [Int64: NeteaseDownloadRecord]) {
        for record in records.values {
            publishedLocalSourceIDs[record.relativePath] = record.songID
        }
    }

    private func pruneRetiredLocalSourceIDs(store: NeteaseDownloadStore) {
        guard !publishedLocalSourceIDs.isEmpty else { return }
        publishedLocalSourceIDs = publishedLocalSourceIDs.filter { path, songID in
            container.songLibrary.localSong(id: path) != nil
                || store.records[songID]?.relativePath == path
                || importingPaths.contains(path)
        }
    }

    private func offlineSong(_ id: String) -> LibrarySongItem? {
        guard let store = account.downloads, let value = songID(id), let record = store.records[value],
              availablePaths[value] == record.relativePath else { return nil }
        return song(record, id: id, isAvailable: true)
    }

    private func song(_ record: NeteaseDownloadRecord, id: String, isAvailable: Bool? = nil) -> LibrarySongItem {
        let local = container.songLibrary.song(id: record.relativePath)
        let value = record.song
        let hasFile = isAvailable ?? (availablePaths[value.id] == record.relativePath)
        let owner = OnlineSongIdentity.parseOwnerAndSong(id).map { Int64($0.ownerID) } ?? account.profile?.userID
        let localHasArtwork = local.map {
            $0.artwork != .missing || $0.artworkURL != nil || $0.artworkData != nil
        } ?? false
        let artwork: Artwork
        let artworkURL: URL?
        if localHasArtwork {
            artwork = local?.artwork ?? .missing
            artworkURL = local?.artworkURL
        } else {
            let fallback = fallbackOnlineArtwork(for: value.artworkURL, owner: owner)
            artwork = fallback.artwork
            artworkURL = fallback.url
        }
        return OnlineSongProjector.makeSong(value, id: id, artwork: artwork,
            artworkURL: artworkURL, favorite: account.songFavorite(value.id, owner: owner) ?? .unliked,
            downloaded: .init(record: record, localSong: local,
                unavailabilityReason: !hasFile && account.music?.userID == nil ? "请登录网易云账号后重试" : nil))
    }

    private func fallbackOnlineArtwork(for remote: URL?, owner: Int64?) -> (artwork: Artwork, url: URL?) {
        guard let remote else { return (.missing, nil) }
        if let music = account.music, let musicOwner = music.userID, owner == nil || musicOwner == owner {
            if let file = music.cachedArtworkURL(remote) { return (.file(file), file) }
            return (.deferred(id: DeferredArtworkKey(domain: .music, session: music.sessionRevision, url: remote).rawValue, placeholder: .missing), nil)
        }
        if let home = account.home, let homeOwner = home.userID, owner == nil || homeOwner == owner {
            if let file = home.cachedArtworkURL(remote: remote) { return (.file(file), file) }
            return (.deferred(id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue, placeholder: .missing), nil)
        }
        return (.missing, nil)
    }

    private func makeDownloadedAlbums(albumGroups: [(albumID: Int64, firstRecord: NeteaseDownloadRecord)],
                                      localSongs: [String: LibrarySongItem]) -> [LibraryShelfItem] {
        return albumGroups.map { albumID, first in
            let routeID = "catalog:album:\(albumID)"
            let local = localSongs[first.relativePath] ?? container.songLibrary.song(id: first.relativePath)
            let subtitle = first.metadata.albumArtist.isEmpty ? first.song.artist : first.metadata.albumArtist
            return LibraryShelfItem(
                id: routeID,
                title: first.song.album,
                subtitle: subtitle,
                artwork: local?.artwork ?? .missing,
                route: .album(routeID),
                addedOrder: LibraryRecentAdditions.addedOrder(for: first.downloadedAt),
                year: first.metadata.year ?? local?.year,
                albumBackdrop: local?.artworkBackdrop
            )
        }
    }

    static func guestDownloadSongID(_ id: String) -> Int64? {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "catalog-guest" || parts[0] == "home-guest" || parts[0] == "search-guest",
              let songID = Int64(parts[1]), songID > 0 else { return nil }
        return songID
    }

    private func songID(_ id: String) -> Int64? {
        if let value = byPath[id] { return value }
        return OnlineSongIdentity.parseOwnerAndSong(id)?.songID
    }

    private static func albumID(_ id: String) -> Int64? {
        CatalogRouteIdentity.parseAlbumID(id)
    }

    private func collectionKey(_ route: LibraryRoute) -> String? {
        switch route {
        case .album(let id):
            if let value = Self.albumID(id) { return "album:\(value)" }
        case .playlist(let id):
            let identity = PlaylistRouteIdentity(id)
            if identity == .favorites, let value = account.music?.playlists.first(where: \.isFavorites)?.id { return "playlist:\(value)" }
            if let value = identity.onlinePlaylistNumber { return "playlist:\(value)" }
        default: break
        }
        return nil
    }

    private func collectionIDs(_ route: LibraryRoute) -> [Int64]? {
        guard let key = collectionKey(route), let store = account.downloads else { return nil }
        if let collection = store.collections[key] { return collection.orderedSongIDs }
        return nil
    }

    private func localPlaylistIDs(_ route: LibraryRoute) -> [Int64]? {
        guard case .playlist(let id) = route, let playlist = container.playlistLibrary.playlist(id),
              !playlist.isReadOnly else { return nil }
        return container.playlistLibrary.songs(in: id).compactMap { songID($0.id) }
    }

    private func remapRemovedRecords(_ records: [NeteaseDownloadRecord]) {
        let replacements = Self.removedFileReplacements(records: records) {
            song($0, id: $1, isAvailable: false)
        }
        guard !replacements.isEmpty else { return }
        container.player.remapSongReferences(replacements)
        container.playlistLibrary.remapSongReferences(replacements)
    }

    private func remapLocalReferences(ids: [Int64]) {
        guard let store = account.downloads else { return }
        remapRemovedRecords(ids.compactMap { store.records[$0] })
    }

    static func removedFileReplacements(records: [NeteaseDownloadRecord],
                                        project: (NeteaseDownloadRecord, String) -> LibrarySongItem) -> [String: LibrarySongItem] {
        var replacements: [String: LibrarySongItem] = [:]
        for record in records {
            guard let owner = record.ownerID else { continue }
            let identity = OnlineSongIdentity.format(owner: owner, song: record.songID)
            replacements[record.relativePath] = project(record, identity)
        }
        return replacements
    }

    private func currentPlaylistSongIDs(_ route: LibraryRoute) -> [Int64]? {
        guard case .playlist(let id) = route else { return nil }
        let identity = PlaylistRouteIdentity(id)
        if identity == .favorites {
            let visibleIDs = container.favorites.compactMap { songID($0.id) }
            let likedIDs = account.music?.likedIDs.sorted() ?? []
            let merged = Self.mergedUniqueSongIDs(visibleIDs, likedIDs)
            return merged.isEmpty ? nil : merged
        }
        let visibleIDs = container.playlistLibrary.songs(in: id).compactMap { songID($0.id) }
        let onlineIDs: [Int64]
        if let number = identity.onlinePlaylistNumber {
            onlineIDs = account.music?.fullTrackIDs(number) ?? account.home?.cachedDetail(id: number)?.orderedTrackIDs ?? []
        } else {
            onlineIDs = []
        }
        let merged = Self.mergedUniqueSongIDs(visibleIDs, onlineIDs)
        return merged.isEmpty ? nil : merged
    }

    private func downloadedStateIDs(_ route: LibraryRoute) -> [Int64]? {
        if case .playlist(let id) = route, let current = currentPlaylistSongIDs(route), !current.isEmpty {
            let identity = PlaylistRouteIdentity(id)
            let hasFullOnlineIDs = identity.onlinePlaylistNumber.flatMap { account.music?.fullTrackIDs($0) }?.isEmpty == false
            if identity == .favorites || hasFullOnlineIDs || !container.playlistLibrary.onlineHasMore.contains(id) {
                return current
            }
            if let snapshot = collectionIDs(route) {
                return Self.mergedUniqueSongIDs(current, snapshot)
            }
            return current
        }
        if let ids = collectionIDs(route), !ids.isEmpty { return ids }
        return localPlaylistIDs(route)
    }

    private func removalIDs(_ route: LibraryRoute) -> [Int64]? {
        var groups: [[Int64]] = []
        if let ids = currentPlaylistSongIDs(route) { groups.append(ids) }
        if let ids = collectionIDs(route) { groups.append(ids) }
        if let ids = localPlaylistIDs(route) { groups.append(ids) }
        if let key = collectionKey(route), let store = account.downloads,
           key.hasPrefix("album:"), let id = Int64(key.dropFirst(6)), id > 0 {
            let ids = store.records.values.filter { $0.song.albumID == id }.map(\.songID)
            if !ids.isEmpty { groups.append(ids) }
        }
        let merged = Self.mergedUniqueSongIDs(groups)
        return merged.isEmpty ? nil : merged
    }

    static func mergedUniqueSongIDs(_ lists: [Int64]...) -> [Int64] {
        mergedUniqueSongIDs(lists)
    }

    static func mergedUniqueSongIDs(_ lists: [[Int64]]) -> [Int64] {
        var seen: Set<Int64> = []
        var result: [Int64] = []
        for list in lists {
            for id in list where seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    private func download(_ route: LibraryRoute) -> Bool {
        guard let store = account.downloads else { return false }
        if collectionKey(route) == nil, let ids = localPlaylistIDs(route), !ids.isEmpty {
            guard container.downloads.beginDownload() else { return true }
            enqueue(route: route, songIDs: ids) { try await store.enqueue(songIDs: ids, forLocalPlaylist: true) }
            return true
        }
        guard let key = collectionKey(route),
              let id = key.split(separator: ":").last.flatMap({ Int64($0) }) else { return false }
        guard container.downloads.beginDownload() else { return true }
        enqueue(route: route) {
            if key.hasPrefix("album:") { try await store.enqueueAlbum(id: id) }
            else { try await store.enqueuePlaylist(id: id) }
        }
        return true
    }

    private func enqueue(route: LibraryRoute? = nil, songIDs: [Int64]? = nil, _ operation: @escaping @MainActor () async throws -> Void) {
        guard let store = account.downloads else { return }
        if let error = store.storageRestoreError {
            container.toasts.show(.error(error))
            return
        }
        guard store.userID != nil else {
            if account.sessionOwnerID == nil { requestLogin?() }
            else { container.toasts.show(.error("正在准备下载，请稍后重试。")) }
            return
        }
        if let route, resolving[route] != nil { return }
        let id = UUID()
        let revision = store.sessionRevision
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if let route, self.resolving[route]?.id == id { self.resolving.removeValue(forKey: route) }
                self.publishStates()
            }
            do {
                try Task.checkCancellation()
                guard store.sessionRevision == revision else { return }
                try await operation()
            }
            catch is CancellationError { }
            catch {
                guard store.sessionRevision == revision, !Task.isCancelled else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
        if let route {
            activeDownloadRoutes.insert(route)
            resolving[route] = Preparation(id: id, songIDs: songIDs, task: task)
            publishStates()
        }
    }

    private func observePlaylists() {
        withObservationTracking {
            _ = container.songLibrary.onlineSongs
            _ = container.songLibrary.favoriteSongs
            _ = account.music?.likedIDs
            _ = container.playlistLibrary.onlineHasMore
            for playlist in container.playlistLibrary.playlists where !playlist.isDownloadedSnapshot {
                _ = container.playlistLibrary.songs(in: playlist.id)
                if let number = PlaylistRouteIdentity(playlist.id).onlinePlaylistNumber {
                    _ = account.music?.fullTrackIDs(number)
                }
            }
            if let collections = account.downloads?.collections.values {
                for collection in collections where collection.kind == .playlist {
                    _ = account.home?.cachedDetail(id: collection.id)
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publishStates()
                self?.observePlaylists()
            }
        }
    }

    struct ProgressIndex {
        struct Collection {
            let members: [Int64: Int]
            var summary: LibraryDownloads.CollectionState
            var progressSum = 0.0

            init(members: [Int64: Int], totalCount: Int, isResolving: Bool) {
                self.members = members
                summary = .init(totalCount: totalCount, completedCount: 0, activeCount: 0,
                                failedCount: 0, progress: 0, isResolving: isResolving)
            }

            mutating func adjust(from old: LibraryDownloads.SongState?, to new: LibraryDownloads.SongState?, count: Int) {
                let previous = Self.contribution(old), next = Self.contribution(new)
                summary.completedCount += count * (next.completed - previous.completed)
                summary.activeCount += count * (next.active - previous.active)
                summary.failedCount += count * (next.failed - previous.failed)
                progressSum += Double(count) * (next.progress - previous.progress)
                summary.progress = min(1, max(0, progressSum / Double(max(1, summary.totalCount))))
            }

            private static func contribution(_ state: LibraryDownloads.SongState?)
                -> (completed: Int, active: Int, failed: Int, progress: Double) {
                switch state {
                case .downloaded: (1, 0, 0, 1)
                case .finishing: (0, 1, 0, 1)
                case .downloading(let value): (0, 1, 0, min(1, max(0, value)))
                case .waiting, .queued: (0, 1, 0, 0)
                case .failed: (0, 0, 1, 0)
                case nil: (0, 0, 0, 0)
                }
            }
        }

        private var states: [Int64: LibraryDownloads.SongState] = [:]
        private var collections: [LibraryRoute: Collection] = [:]
        private var routesBySong: [Int64: [LibraryRoute: Int]] = [:]

        init(states: [Int64: LibraryDownloads.SongState] = [:], collections: [LibraryRoute: Collection] = [:]) {
            self.states = states
            self.collections = collections
            for (route, collection) in collections {
                for (songID, count) in collection.members {
                    routesBySong[songID, default: [:]][route] = count
                    self.collections[route]?.adjust(from: nil, to: states[songID], count: count)
                }
            }
        }

        var values: [LibraryRoute: LibraryDownloads.CollectionState] { collections.mapValues(\.summary) }

        mutating func update(_ id: Int64, to new: LibraryDownloads.SongState?) -> [LibraryRoute: LibraryDownloads.CollectionState] {
            let old = states[id]
            states[id] = new
            guard old != new, let routes = routesBySong[id] else { return [:] }
            var values: [LibraryRoute: LibraryDownloads.CollectionState] = [:]
            for (route, count) in routes {
                collections[route]?.adjust(from: old, to: new, count: count)
                values[route] = collections[route]?.summary
            }
            return values
        }
    }

    static func projectedState(_ state: NeteaseDownloadState) -> LibraryDownloads.SongState {
        switch state {
        case .queued: .queued
        case .waiting: .waiting
        case .downloading(let progress): .downloading(progress)
        case .processing: .downloaded
        case .downloaded: .downloaded
        case .failed(let message): .failed(message)
        }
    }

    private func publishProgress(_ id: Int64) {
        guard let store = account.downloads, let state = store.states[id] else { return }
        let shown = Self.projectedState(store.presentationState(state))
        var aliases = progressAliases[id, default: []]
        if let owner = store.userID { aliases.insert("netease:\(owner):\(id)") }
        if let record = store.records[id] { aliases.insert(record.relativePath) }
        container.downloads.update(states: Dictionary(uniqueKeysWithValues: aliases.map { ($0, shown) }),
                                   collections: progressIndex.update(id, to: store.isSongSelection(id) ? nil : shown))
    }

    private func publishStates() {
        guard let store = account.downloads else { return }
        let states = store.states.mapValues { Self.projectedState(store.presentationState($0)) }
        var values: [String: LibraryDownloads.SongState] = [:]
        var managed: Set<String> = []
        var aliases = stateAliases
        var collections: [LibraryRoute: ProgressIndex.Collection] = [:]
        for collection in store.collections.values {
            var members: [Int64: Int] = [:]
            for id in collection.orderedSongIDs { members[id, default: 0] += 1 }
            let routes: [LibraryRoute]
            if collection.kind == .album {
                routes = [.album("catalog:album:\(collection.id)")]
            } else {
                var playlistRoutes = ["netease-playlist:\(collection.ownerID):\(collection.id)",
                                      "downloaded:playlist:\(collection.id)", "home:playlist:\(collection.id)"].map(LibraryRoute.playlist)
                if let music = account.music, music.userID == collection.ownerID,
                   music.playlists.first(where: \.isFavorites)?.id == collection.id {
                    playlistRoutes.append(.playlist("favorites"))
                }
                routes = playlistRoutes
            }
            for route in routes {
                if collection.kind == .playlist, route == .playlist("home:playlist:\(collection.id)"),
                   let liveIDs = account.music?.fullTrackIDs(collection.id) ?? account.home?.cachedDetail(id: collection.id)?.orderedTrackIDs,
                   !liveIDs.isEmpty {
                    var liveMembers: [Int64: Int] = [:]
                    for id in liveIDs { liveMembers[id, default: 0] += 1 }
                    collections[route] = .init(members: liveMembers, totalCount: liveIDs.count,
                                               isResolving: resolving[route] != nil)
                } else {
                    collections[route] = .init(members: members, totalCount: collection.orderedSongIDs.count,
                                               isResolving: resolving[route] != nil)
                }
            }
        }
        if let favoritesCollection = livePlaylistCollection(
            for: .playlist("favorites"),
            songs: container.favorites,
            extraSongIDs: account.music?.likedIDs.sorted() ?? [],
            aliases: &aliases
        ) {
            collections[.playlist("favorites")] = favoritesCollection
        }
        for playlist in container.playlistLibrary.playlists where !playlist.isDownloadedSnapshot && playlist.id != "favorites" {
            let route = LibraryRoute.playlist(playlist.id)
            let songs = container.playlistLibrary.songs(in: playlist.id)
            let onlineNumber = PlaylistRouteIdentity(playlist.id).onlinePlaylistNumber
            let extraIDs: [Int64]
            if let onlineNumber {
                if let fullIDs = account.music?.fullTrackIDs(onlineNumber), !fullIDs.isEmpty {
                    extraIDs = fullIDs
                } else if container.playlistLibrary.onlineHasMore.contains(playlist.id) {
                    extraIDs = collectionIDs(route) ?? []
                } else {
                    extraIDs = []
                }
            } else {
                extraIDs = []
            }
            guard let live = livePlaylistCollection(for: route, songs: songs, extraSongIDs: extraIDs, aliases: &aliases) else {
                continue
            }
            collections[route] = live
            if let onlineNumber {
                let homeRoute = LibraryRoute.playlist("home:playlist:\(onlineNumber)")
                if collections[homeRoute] != nil { collections[homeRoute] = live }
            }
        }
        for route in resolving.keys where collections[route] == nil {
            collections[route] = .init(members: [:], totalCount: 0, isResolving: true)
        }

        for record in store.records.values {
            aliases[record.songID, default: []].insert(record.relativePath)
            if let owner = record.ownerID { aliases[record.songID, default: []].insert("netease:\(owner):\(record.songID)") }
            if let owner = store.userID { aliases[record.songID, default: []].insert("netease:\(owner):\(record.songID)") }
            managed.formUnion(aliases[record.songID, default: []])
        }
        for (id, state) in states {
            if let owner = store.userID { aliases[id, default: []].insert("netease:\(owner):\(id)") }
            for alias in aliases[id, default: []] { values[alias] = state; managed.insert(alias) }
        }
        progressAliases = aliases
        let individual = Set(states.keys.filter(store.isSongSelection))
        let individualAliases = Set(individual.flatMap { aliases[$0] ?? [] })
        progressIndex = ProgressIndex(states: states.filter { !individual.contains($0.key) }, collections: collections)
        let summaries = progressIndex.values
        container.downloads.publish(states: values, managedSongIDs: managed, individualSongIDs: individualAliases)
        container.downloads.publishCollections(summaries)
        reconcileActivePlaylistRemovals(store: store, summaries: summaries, collections: collections)
    }

    private func livePlaylistCollection(for route: LibraryRoute,
                                        songs: [LibrarySongItem],
                                        extraSongIDs: [Int64] = [],
                                        aliases: inout [Int64: Set<String>]) -> ProgressIndex.Collection? {
        var members: [Int64: Int] = [:]
        var localSongIDs: [String] = []
        var seenOnline: Set<Int64> = []
        for song in songs {
            if let id = songID(song.id) {
                members[id, default: 0] += 1
                seenOnline.insert(id)
                aliases[id, default: []].insert(song.id)
            } else {
                localSongIDs.append(song.id)
            }
        }
        var totalCount = songs.count
        for id in extraSongIDs where seenOnline.insert(id).inserted {
            members[id, default: 0] += 1
            totalCount += 1
        }
        guard !members.isEmpty else { return nil }
        var collection = ProgressIndex.Collection(members: members, totalCount: totalCount,
                                                   isResolving: resolving[route] != nil)
        for id in localSongIDs {
            collection.adjust(from: nil, to: container.downloads.state(of: id), count: 1)
        }
        return collection
    }

    func handleImmediatePlaylistTrackRemovals(route: LibraryRoute, songIDs rawIDs: [String]) {
        guard let store = account.downloads else { return }
        let removed = Set(rawIDs.compactMap { songID($0) })
        guard !removed.isEmpty else { return }
        let isActive = activeDownloadPlaylistSongs[route] != nil
            || activeDownloadRoutes.contains(route)
            || resolving[route] != nil
            || container.downloads.collectionState(of: route)?.isActive == true
        guard isActive else { return }
        let key = collectionKey(route)
        let summaries = progressIndex.values
        let toRemove = removed.filter { id in
            (store.records[id] != nil || store.states[id] != nil)
                && !store.isSongSelection(id)
                && !isReferencedByOtherDownloadedCollection(
                    songID: id, excluding: route, excludingKey: key,
                    store: store, summaries: summaries
                )
        }
        if resolving[route] == nil, var tracked = activeDownloadPlaylistSongs[route] {
            tracked.subtract(removed)
            activeDownloadPlaylistSongs[route] = tracked
        }
        guard key != nil || !toRemove.isEmpty else { return }
        let revision = store.sessionRevision
        Task { @MainActor [weak store] in
            guard let store, store.sessionRevision == revision else { return }
            if let key { await store.pruneCollection(key: key, removing: removed) }
            if !toRemove.isEmpty {
                try? await store.remove(songIDs: Array(toRemove))
            }
        }
    }

    private func reconcileActivePlaylistRemovals(store: NeteaseDownloadStore,
                                                 summaries: [LibraryRoute: LibraryDownloads.CollectionState],
                                                 collections: [LibraryRoute: ProgressIndex.Collection]) {
        if activeDownloadSessionRevision != store.sessionRevision {
            activeDownloadSessionRevision = store.sessionRevision
            activeDownloadPlaylistSongs = [:]
            activeDownloadRoutes = []
        }
        activeDownloadRoutes = activeDownloadRoutes.filter { route in
            resolving[route] != nil || summaries[route]?.isActive == true
        }
        var liveSongsByRoute: [LibraryRoute: Set<Int64>] = [:]
        for playlist in container.playlistLibrary.playlists where !playlist.isDownloadedSnapshot {
            let route = LibraryRoute.playlist(playlist.id)
            if playlist.id == "favorites" {
                liveSongsByRoute[route] = Set(currentPlaylistSongIDs(route) ?? [])
                continue
            }
            let current = Set(currentPlaylistSongIDs(route) ?? [])
            if playlist.isReadOnly {
                let onlineNumber = PlaylistRouteIdentity(playlist.id).onlinePlaylistNumber
                let hasLoaded = !current.isEmpty
                    || container.playlistLibrary.loadedOnlinePlaylistIDs.contains(playlist.id)
                    || onlineNumber.flatMap { account.music?.fullTrackIDs($0) } != nil
                guard hasLoaded else { continue }
            }
            liveSongsByRoute[route] = current
        }

        let revision = store.sessionRevision
        for route in Set(activeDownloadPlaylistSongs.keys).union(liveSongsByRoute.keys) {
            let isActive = summaries[route]?.isActive == true
            let isResolving = resolving[route] != nil
            if let previous = activeDownloadPlaylistSongs[route] {
                guard let current = liveSongsByRoute[route] else {
                    if !isActive { activeDownloadPlaylistSongs.removeValue(forKey: route) }
                    continue
                }
                let removed = previous.subtracting(current)
                var deferredDuringResolving: Set<Int64> = []
                if !removed.isEmpty {
                    let key = collectionKey(route)
                    var toRemove: [Int64] = []
                    for id in removed {
                        let hasTrackedDownload = store.records[id] != nil || store.states[id] != nil
                        if !hasTrackedDownload {
                            if isResolving { deferredDuringResolving.insert(id) }
                            continue
                        }
                        guard !store.isSongSelection(id),
                              !isReferencedByOtherDownloadedCollection(
                                songID: id, excluding: route, excludingKey: key,
                                store: store, summaries: summaries
                              ) else { continue }
                        toRemove.append(id)
                    }
                    if key != nil || !toRemove.isEmpty {
                        Task { @MainActor [weak store] in
                            guard let store, store.sessionRevision == revision else { return }
                            if let key { await store.pruneCollection(key: key, removing: removed) }
                            if !toRemove.isEmpty {
                                try? await store.remove(songIDs: toRemove)
                            }
                        }
                    }
                }
                if isActive || !deferredDuringResolving.isEmpty {
                    activeDownloadPlaylistSongs[route] = current.union(deferredDuringResolving)
                } else {
                    activeDownloadPlaylistSongs.removeValue(forKey: route)
                }
            } else if isActive, let current = liveSongsByRoute[route] {
                activeDownloadPlaylistSongs[route] = current
            }
        }
    }

    private func isReferencedByOtherDownloadedCollection(songID: Int64,
                                                         excluding route: LibraryRoute,
                                                         excludingKey: String?,
                                                         store: NeteaseDownloadStore,
                                                         summaries: [LibraryRoute: LibraryDownloads.CollectionState]) -> Bool {
        for collection in store.collections.values where collection.key != excludingKey {
            guard collection.orderedSongIDs.contains(songID) else { continue }
            if collection.kind == .album {
                let albumRoute = LibraryRoute.album("catalog:album:\(collection.id)")
                if store.records[songID] != nil || activeDownloadRoutes.contains(albumRoute) {
                    return true
                }
            } else {
                let otherRoute: LibraryRoute
                if let music = account.music, music.userID == collection.ownerID,
                   music.playlists.first(where: \.isFavorites)?.id == collection.id {
                    otherRoute = .playlist("favorites")
                } else {
                    otherRoute = .playlist("netease-playlist:\(collection.ownerID):\(collection.id)")
                }
                if otherRoute == route { continue }
                if activeDownloadRoutes.contains(otherRoute) { return true }
                if store.records[songID] != nil, summaries[otherRoute]?.isComplete == true { return true }
            }
        }
        for playlist in container.playlistLibrary.playlists where !playlist.isReadOnly && playlist.id != "favorites" {
            let otherRoute = LibraryRoute.playlist(playlist.id)
            guard otherRoute != route else { continue }
            guard container.playlistLibrary.songs(in: playlist.id).contains(where: { self.songID($0.id) == songID }) else { continue }
            if activeDownloadRoutes.contains(otherRoute) { return true }
            if store.records[songID] != nil, summaries[otherRoute]?.isComplete == true { return true }
        }
        return false
    }
}

final class DownloadBackgroundDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        NeteaseDownloadTransport.handleEvents(identifier: identifier, completion: completionHandler)
    }
}
