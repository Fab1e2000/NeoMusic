import SwiftUI

@MainActor
extension AppContainer {
    var downloadedAlbumItems: [LibraryShelfItem] {
        let local = songLibrary.albumIndex.items.filter { !deletedAlbums.ids.contains($0.id) }
        let catalogByID = Dictionary(uniqueKeysWithValues: catalog.albums.map { ($0.id, $0) })
        let netease = catalog.downloadedAlbums.map { download in
            var item = catalogByID[download.id] ?? download
            item.addedOrder = download.addedOrder
            switch item.artwork {
            case .missing, .deferred:
                item.artwork = download.artwork
                item.albumBackdrop = download.albumBackdrop
            default:
                break
            }
            return item
        }
        return (netease + local).map(withPinState).sorted {
            $0.addedOrder == $1.addedOrder ? $0.id < $1.id : $0.addedOrder > $1.addedOrder
        }
    }

    var downloadedPlaylists: [LibraryPlaylistItem] {
        let editable = playlistLibrary.playlists.filter { !$0.isReadOnly }
        let editableIDs = Set(editable.map(\.id))
        let snapshots = playlistLibrary.downloadedSnapshotItems.filter { snapshot in
            guard let alias = playlistLibrary.downloadedOnlineAliases[snapshot.id] else { return true }
            return !editableIDs.contains(alias)
        }
        let candidates = snapshots + editable
        return candidates.compactMap { candidate in
            for song in downloadedPlaylistSourceSongs(candidate.id) {
                guard let available = downloadedPlaylistSong(song) else { continue }
                var item = candidate
                if item.artwork == .playlist { item.artwork = available.artwork }
                return item
            }
            return nil
        }
    }

    private func downloadedPlaylistSourceSongs(_ id: String) -> [LibrarySongItem] {
        id == "favorites" ? favorites : playlistLibrary.songs(in: id)
    }

    func downloadedPlaylistSongs(_ id: String) -> [LibrarySongItem] {
        downloadedPlaylistSourceSongs(id).compactMap(downloadedPlaylistSong)
    }

    private func downloadedPlaylistSong(_ song: LibrarySongItem) -> LibrarySongItem? {
        guard song.unavailabilityReason == nil else { return nil }
        if song.isOnline {
            guard offlineBacking.hasBacking(for: song.id) else { return nil }
            return songLibrary.song(id: song.id) ?? offlineBacking.song(for: song.id) ?? song
        }
        guard !song.displaySource.isCatalogGuest, downloads.isDownloadedSong(song.id) else { return nil }
        return song
    }

    var downloadedSongs: [LibrarySongItem] {
        let backed = songLibrary.offlineBackedSongs.filter {
            $0.unavailabilityReason == nil && !deletedAlbums.ids.contains($0.albumID)
        }
        let downloadedIDs = downloads.downloadedSongIDs
        let pureLocal = songs.filter {
            downloadedIDs.contains($0.id) && $0.unavailabilityReason == nil
        }
        return backed + pureLocal
    }

    func downloadedAlbumSongs(_ id: String) -> [LibrarySongItem] {
        if let onlineAlbumID = CatalogRouteIdentity.parseAlbumID(id) {
            return downloadedSongs.filter { song in
                (song.albumID == id || song.onlineAlbumID == onlineAlbumID)
                    && !deletedAlbums.ids.contains(song.albumID)
            }.sorted(by: LibrarySongItem.albumOrder)
        }
        let downloadedIDs = downloads.downloadedSongIDs
        guard let ids = songLibrary.albumIndex.songIDsByAlbum[id] else { return [] }
        return ids.compactMap { songID -> LibrarySongItem? in
            let isAvailable = downloadedIDs.contains(songID) || offlineBacking.hasBacking(for: songID)
            guard isAvailable, let song = songLibrary.song(id: songID),
                  !deletedAlbums.ids.contains(song.albumID), song.unavailabilityReason == nil else { return nil }
            return song
        }.sorted(by: LibrarySongItem.albumOrder)
    }

    func downloadedAlbumSongs(_ ids: [String]) -> [LibrarySongItem] {
        guard !ids.isEmpty else { return [] }
        let requested = Set(ids)
        let tracksByAlbum = Dictionary(grouping: downloadedSongs.lazy.filter { requested.contains($0.albumID) }, by: \.albumID)
            .mapValues { $0.sorted(by: LibrarySongItem.albumOrder) }
        return ids.flatMap { tracksByAlbum[$0] ?? [] }
    }

    var downloadedArtists: [LibraryArtistEntry] {
        let owner = libraryArtistOwner
        let backed = songLibrary.offlineBackedSongs.filter {
            $0.unavailabilityReason == nil && !deletedAlbums.ids.contains($0.albumID)
        }
        let downloadedIDs = downloads.downloadedSongIDs
        let pureLocal = songs.filter { downloadedIDs.contains($0.id) && $0.unavailabilityReason == nil }
        return LibraryArtistCatalog.make(
            local: pureLocal,
            online: backed,
            subscribed: catalog.artistOwnerID == owner ? catalog.artists : [],
            albums: downloadedAlbumItems,
            owner: owner,
            preferences: artistPreferences,
            isDownloaded: { !OnlineSongIdentity.hasReservedPrefix($0) || offlineBacking.hasBacking(for: $0) }
        ).filter(\.isDownloaded)
    }

    func downloadedAlbumDetail(_ id: String) -> CollectionDetail? {
        guard let item = downloadedAlbumItems.first(where: { $0.id == id }) else { return nil }
        let tracks = downloadedAlbumSongs(id)
        guard !tracks.isEmpty else { return nil }
        let artist = artistPreferences.primaryAlbumArtist(albumCredits: item.artistReferences, tracks: tracks, owner: libraryArtistOwner)
        return CollectionDetail(kind: .album, title: item.title, subtitle: item.subtitle,
            caption: CollectionDetail.releaseYearCaption(item.year), artwork: item.artwork,
            tint: Color(.systemBackground), albumBackdrop: item.albumBackdrop, isInLibrary: item.isInLibrary,
            isPinned: item.isPinned, songs: tracks, route: .downloadedAlbum(id),
            albumArtistRoute: artist.map(LibraryRoute.downloadedArtist))
    }

    var downloadedAlbumRows: [LibraryShelfItem] {
        downloadedAlbumItems.map { item in
            var item = item
            item.route = .downloadedAlbum(item.id)
            return item
        }
    }

    private func downloadedCollection(_ route: LibraryRoute) -> (title: String, songs: [LibrarySongItem])? {
        switch route {
        case .downloadedAlbum(let id):
            return downloadedAlbumDetail(id).map { ($0.title, $0.songs) }
        case .downloadedPlaylist(let id):
            return playlistLibrary.playlist(id).map { ($0.title, downloadedPlaylistSongs(id)) }
        case .downloadedArtist(let id):
            return downloadedArtists.first(where: { $0.id == id }).map { ($0.name, $0.songs) }
        default: return nil
        }
    }

    var downloadedMenuActions: CollectionMenuActions {
        var actions = menuActions
        let ordinary = actions
        func original(_ route: LibraryRoute) -> LibraryRoute {
            switch route {
            case .downloadedAlbum(let id): .album(id)
            case .downloadedPlaylist(let id): .playlist(id)
            case .downloadedArtist(let id): .libraryArtist(id)
            default: route
            }
        }
        actions.play = { route, shuffled in
            guard let collection = self.downloadedCollection(route), !collection.songs.isEmpty else { return }
            self.player.requestPlay(collection.songs, from: collection.title, shuffled: shuffled,
                                    collection: self.playbackCollection(route))
        }
        actions.playNext = { route in
            guard let collection = self.downloadedCollection(route), !collection.songs.isEmpty else { return }
            self.player.insertNext(collection.songs)
            self.toasts.show(.playingNext)
        }
        actions.playLater = { route in
            guard let collection = self.downloadedCollection(route), !collection.songs.isEmpty else { return }
            self.player.appendLater(collection.songs)
            self.toasts.show(.addedToQueue)
        }
        actions.addToPlaylist = { route in
            guard let collection = self.downloadedCollection(route), !collection.songs.isEmpty else { return }
            self.playlistLibrary.pendingAddition = .init(songs: collection.songs)
        }
        actions.toggleFavorite = { ordinary.toggleFavorite(original($0)) }
        actions.addToLibrary = { _ in }
        actions.canAddToLibrary = { _ in false }
        actions.togglePin = { ordinary.togglePin(original($0)) }
        actions.showsPlaylistEditingActions = { _ in false }
        actions.canDelete = { _ in false }
        actions.canDownload = { _ in false }
        actions.isDownloaded = { self.downloadedCollection($0)?.songs.isEmpty == false }
        actions.canRemoveDownload = { self.downloadedCollection($0)?.songs.contains(where: self.downloads.canRemove) == true }
        actions.removeDownload = { route in
            if self.collectionDownloads?.removeDownloadedCollection(original(route)) == true { return }
            guard let collection = self.downloadedCollection(route) else { return }
            self.downloads.requestRemoval(collection.songs)
        }
        actions.defersQueueNotice = true
        return actions
    }
}
