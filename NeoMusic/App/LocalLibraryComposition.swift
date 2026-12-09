import FrontAMNavigation
import FrontAMPlayer
import SwiftUI

@MainActor
struct CollectionDownloadHandling {
    var download: ((LibraryRoute) -> Bool)?
    var remove: ((LibraryRoute) -> Bool)?
    var downloadedState: ((LibraryRoute) -> Bool?)?
    var canDownload: ((LibraryRoute) -> Bool)?
    var canRemoveDownload: ((LibraryRoute) -> Bool)?
    var stop: ((LibraryRoute) -> Void)?
}

typealias AppLibrary = LocalLibrary

extension CollectionDetail {
    static func releaseYearCaption(_ year: Int?, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let year else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let format = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).year()
        return calendar.date(from: DateComponents(year: year, month: 1, day: 1))?.formatted(format)
    }
}

@MainActor
extension AppContainer {
    var songs: [LibrarySongItem] { runtime.localSongs }
    var allSongs: [LibrarySongItem] { runtime.allSongs }
    func downloadedSong(for song: LibrarySongItem) -> LibrarySongItem? {
        guard let file = songLibrary.downloadedFileID?(song.id) else { return nil }
        return songLibrary.song(id: file)
    }

    private func song(id: String) -> LibrarySongItem? {
        guard let song = songLibrary.song(id: id), song.isOnline || !deletedAlbums.ids.contains(song.albumID) else { return nil }
        return song
    }
    var favorites: [LibrarySongItem] {
        Self.favoriteRows(online: songLibrary.onlineSongs, favorites: songLibrary.favoriteSongs,
                     downloadedSongID: { catalog.downloadedOnlineSongID?($0) })
            .filter { $0.isOnline || !deletedAlbums.ids.contains($0.albumID) }
    }

    static func favoriteRows(online: [LibrarySongItem],
                             favorites: [LibrarySongItem],
                             downloadedSongID: (String) -> Int64?) -> [LibrarySongItem] {
        var onlineBySongID: [Int64: LibrarySongItem] = [:]
        for song in online where song.isFavorite {
            guard let id = song.onlineSongID, onlineBySongID[id] == nil else { continue }
            onlineBySongID[id] = song
        }
        var seen: Set<String> = []
        var items: [LibrarySongItem] = []
        items.reserveCapacity(favorites.count + onlineBySongID.count)
        for song in favorites {
            let shown = song.isOnline ? song : downloadedSongID(song.id).flatMap { onlineBySongID[$0] } ?? song
            if seen.insert(shown.id).inserted { items.append(shown) }
        }
        for song in online where song.isFavorite {
            if seen.insert(song.id).inserted { items.append(song) }
        }
        return SongLibrary.orderedFavorites(items)
    }
    private func albumSongs(_ id: String) -> [LibrarySongItem] {
        guard !deletedAlbums.ids.contains(id) else { return [] }
        return songLibrary.albumIndex.songIDsByAlbum[id, default: []].compactMap { songLibrary.song(id: $0) }
    }
    func isAlbumDownloaded(_ id: String) -> Bool { !albumSongs(id).isEmpty }
    var albums: [LibraryShelfItem] {
        catalog.albums + songLibrary.albumIndex.items.filter { !deletedAlbums.ids.contains($0.id) }.map(withPinState)
    }
    private func albumItem(_ id: String) -> LibraryShelfItem? {
        guard !deletedAlbums.ids.contains(id), let item = songLibrary.albumIndex.itemsByID[id] else { return nil }
        return withPinState(item)
    }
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

    private func withPinState(_ album: LibraryShelfItem) -> LibraryShelfItem {
        var album = album
        album.isPinned = pinnedAlbums.ids.contains(album.id)
        if !CatalogRouteIdentity.isCatalogID(album.id) { album.isFavorite = favoriteAlbums.ids.contains(album.id) }
        return album
    }

    var allRecentlyAdded: [LibraryShelfItem] { recentAdditions() }
    var recentlyAdded: [LibraryShelfItem] { recentAdditions(limit: 6) }

    private func recentAdditions(limit: Int? = nil) -> [LibraryShelfItem] {
        let playlists = playlistLibrary.playlists.filter { !$0.isSystem }.map { playlist in
            var shown = playlist
            if limit == nil { shown.artwork = playlistLibrary.displayArtwork(of: playlist) }
            var item = shown.shelfItem
            if !playlist.isReadOnly { item.subtitle = "我" }
            return (item, playlist.addedAt)
        }
        let albumItems = albums.map { album in
            (album, LibraryRecentAdditions.date(forAddedOrder: album.addedOrder))
        }
        let added = playlistLibrary.recentlyAddedSongs()
        let hiddenAlbums = deletedAlbums.ids
        var songItems = songLibrary.favoriteSongs.compactMap { song -> (LibrarySongItem, Date?)? in
            guard added[song.id] == nil, song.isOnline || !hiddenAlbums.contains(song.albumID) else { return nil }
            return (song, song.favoriteAddedAt)
        }
        for (id, entry) in added {
            let visible = songLibrary.visibleSong(id: id).flatMap {
                $0.isOnline || !hiddenAlbums.contains($0.albumID) ? $0 : nil
            }
            let song = visible ?? entry.song
            songItems.append((song, song.favoriteAddedAt.map { max($0, entry.addedAt) } ?? entry.addedAt))
        }
        let ordered = LibraryRecentAdditions.ordered(collections: playlists + albumItems, songs: songItems, limit: limit)
        guard limit != nil else { return ordered }
        return ordered.map { item in
            guard case .playlist(let id) = item.route, let playlist = playlistLibrary.playlist(id) else { return item }
            var shown = item
            shown.artwork = playlistLibrary.displayArtwork(of: playlist)
            return shown
        }
    }

    var musicPickerSource: MusicPickerSource {
        MusicPickerSource(
            songs: { self.allSongs },
            libraryArtists: { self.libraryArtists },
            albums: { self.albums.map(self.withPinState) },
            downloadedAlbums: { self.downloadedAlbumItems },
            recentlyAdded: { self.allRecentlyAdded },
            recentlyPlayed: { self.player.recentlyPlayedSongs },
            sessionID: { self.catalog.activeArtistSession?() },
            favoriteSongs: { self.favorites },
            prepareCompletePlaylist: { id in
                if let complete = self.playlistLibrary.completeOnlinePlaylist { return await complete(id) }
                return await self.playlistLibrary.prepareCompleteCollection(id)
            },
            hasReceivedPlaylistDetail: playlistLibrary.hasReceivedPlaylistDetail(for:),
            playlistLibrary: playlistLibrary,
            albumSongs: { self.albumSongs($0) },
            downloadedAlbumSongs: { self.downloadedAlbumSongs($0) },
            loadAlbumSongs: { id in
                if CatalogRouteIdentity.isCatalogID(id), let load = self.catalog.loadAlbumSongs {
                    return try await load(id)
                }
                return self.albumSongs(id)
            },
            loadArtistDetail: { id in
                if CatalogRouteIdentity.isCatalogID(id), let load = self.catalog.loadArtistDetail {
                    return try await load(id)
                }
                return nil
            },
            canOpenCatalogArtist: CatalogRouteIdentity.isCatalogID,
            songByID: { self.songForMenu($0) }
        )
    }

    func playLibrarySong(_ id: String) {
        guard let song = songForMenu(id) else { return }
        playSongs([song], shuffled: false)
    }

    func songForMenu(_ id: String) -> LibrarySongItem? {
        song(id: id) ?? playlistLibrary.containedSong(id)
    }

    var pinned: [LibraryShelfItem] {
        let albumIDs = pinnedAlbums.ids
        let online = catalog.albums.filter { albumIDs.contains($0.id) }.map(withPinState)
        let local = albumIDs.sorted().compactMap(albumItem)
        var items = playlistLibrary.pinnedPlaylists.map(\.shelfItem) + online + local
        let artistIDs = Set(artistPreferences.pins(for: libraryArtistOwner).keys)
        if !artistIDs.isEmpty {
            items += libraryArtists(matching: artistIDs).filter(\.isPinned).sorted(byName: \.name).map(\.shelfItem)
        }
        return pinnedOrder.ordered(items) { $0.route.flatMap(PinnedOrderID.init(route:)) }
    }

    @discardableResult
    func reorderPinned(_ routes: [LibraryRoute]) -> Bool {
        let items = pinned
        let visible = items.compactMap { $0.route.flatMap(PinnedOrderID.init(route:)) }
        let requested = routes.compactMap(PinnedOrderID.init(route:))
        guard visible.count == items.count, requested.count == routes.count else { return false }
        return pinnedOrder.reorder(visible: visible, to: requested)
    }


    var downloadedPlaylists: [LibraryPlaylistItem] {
        let candidates = playlistLibrary.downloadedSnapshotItems + playlistLibrary.playlists.filter { !$0.isReadOnly }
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

    private func downloadedPlaylistSongs(_ id: String) -> [LibrarySongItem] {
        downloadedPlaylistSourceSongs(id).compactMap(downloadedPlaylistSong)
    }

    private func downloadedPlaylistSong(_ song: LibrarySongItem) -> LibrarySongItem? {
        if song.isOnline || song.displaySource.isCatalogGuest {
            guard let local = downloadedSong(for: song) ?? prepareSongForLibraryAction?(song),
                  !local.isOnline, !local.displaySource.isCatalogGuest, local.unavailabilityReason == nil,
                  downloads.isDownloadedSong(local.id) else { return nil }
            return local
        }
        guard downloads.isDownloadedSong(song.id), song.unavailabilityReason == nil else { return nil }
        return song
    }

    private var downloadedSongs: [LibrarySongItem] {
        let downloadedIDs = downloads.downloadedSongIDs
        return songs.filter { downloadedIDs.contains($0.id) && $0.unavailabilityReason == nil }
    }

    private func downloadedAlbumSongs(_ id: String) -> [LibrarySongItem] {
        let downloadedIDs = downloads.downloadedSongIDs
        guard let ids = songLibrary.albumIndex.songIDsByAlbum[id] else { return [] }
        return ids.compactMap { songID -> LibrarySongItem? in
            guard downloadedIDs.contains(songID), let song = songLibrary.song(id: songID),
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

    private var downloadedArtists: [LibraryArtistEntry] {
        let owner = libraryArtistOwner
        return LibraryArtistCatalog.make(local: downloadedSongs, online: [],
                                  subscribed: catalog.artistOwnerID == owner ? catalog.artists : [],
                                  albums: downloadedAlbumItems, owner: owner,
                                  preferences: artistPreferences,
                                  downloadedID: { catalog.downloadedOnlineSongID?($0) }).filter(\.isDownloaded)
    }

    private func downloadedAlbumDetail(_ id: String) -> CollectionDetail? {
        guard let item = downloadedAlbumItems.first(where: { $0.id == id }) else { return nil }
        let tracks = downloadedAlbumSongs(id)
        guard !tracks.isEmpty else { return nil }
        let artist = artistPreferences.primaryAlbumArtist(albumCredits: item.artistReferences, tracks: tracks, owner: libraryArtistOwner)
        return CollectionDetail(kind: .album, title: item.title, subtitle: item.subtitle,
            caption: CollectionDetail.releaseYearCaption(item.year), artwork: item.artwork,
            tint: Color(.systemBackground), albumBackdrop: item.albumBackdrop, isFavorite: item.isFavorite,
            isPinned: item.isPinned, songs: tracks, route: .downloadedAlbum(id),
            albumArtistRoute: artist.map(LibraryRoute.downloadedArtist))
    }

    private var downloadedAlbumRows: [LibraryShelfItem] {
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

    private var downloadedMenuActions: CollectionMenuActions {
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
        actions.togglePin = { ordinary.togglePin(original($0)) }
        actions.showsPlaylistEditingActions = { _ in false }
        actions.canDelete = { _ in false }
        actions.canDownload = { _ in false }
        actions.isDownloaded = { self.downloadedCollection($0)?.songs.isEmpty == false }
        actions.canRemoveDownload = { self.downloadedCollection($0)?.songs.contains(where: self.downloads.canRemove) == true }
        actions.removeDownload = { route in
            guard let collection = self.downloadedCollection(route) else { return }
            self.downloads.requestRemoval(collection.songs)
        }
        actions.defersQueueNotice = true
        return actions
    }

    var playlists: [LibraryPlaylistItem] { playlistLibrary.playlists }
    var artists: [LibraryArtistItem] { catalog.artists }

    private var libraryArtistOwner: String? { catalog.activeArtistOwner?() }

    var libraryArtists: [LibraryArtistEntry] { libraryArtists(matching: nil) }

    private func libraryArtists(matching identities: Set<LibraryArtistIdentity>?) -> [LibraryArtistEntry] {
        let owner = libraryArtistOwner
        let catalogIDs: Set<String>? = identities.map { ids in Set(ids.compactMap { $0.onlineRoute.flatMap { route in
            if case .artist(let id) = route { return id }
            return nil
        } }) }
        func matches(_ song: LibrarySongItem) -> Bool {
            guard let identities else { return true }
            if !song.artistReferences.isEmpty {
                return song.artistReferences.contains { catalogIDs?.contains($0.id) == true }
            }
            guard !song.isOnline else { return false }
            return LibraryArtistPreferences.localCredits(for: song).contains {
                artistPreferences.localIdentity(for: $0).map(identities.contains) == true
            }
        }
        let allLocal = songs
        let local = identities == nil ? allLocal : allLocal.filter(matches)
        var online: [LibrarySongItem] = []
        var collected: [LibraryShelfItem] = []
        var subscribed: [LibraryArtistItem] = []
        if let owner, catalogIDs?.isEmpty != true {
            let additions = playlistLibrary.recentlyAddedSongs()
            let downloaded: Set<Int64> = identities == nil ? [] : Set(allLocal.compactMap { catalog.downloadedOnlineSongID?($0.id) })
            for playlist in playlistLibrary.playlists where !playlist.isSystem
                && (playlist.sourceOwnerID == nil || playlist.sourceOwnerID == owner) {
                for track in playlistLibrary.songs(in: playlist.id) where track.isOnline {
                    var song = songLibrary.song(id: track.id) ?? track
                    guard matches(song), song.onlineSongID.map(downloaded.contains) != true else { continue }
                    if let date = additions[track.id]?.addedAt {
                        song.addedOrder = max(song.addedOrder, LibraryRecentAdditions.addedOrder(for: date))
                    }
                    online.append(song)
                }
            }
            online += songLibrary.onlineSongs.filter {
                $0.isFavorite && matches($0) && $0.onlineSongID.map(downloaded.contains) != true
            }
            let trackAlbums = identities.map { _ in Set(online.map(\.albumID) + local.map(\.albumID)) }
            collected = catalog.albums.filter { album in
                guard album.sourceOwnerID == owner else { return false }
                return catalogIDs == nil || trackAlbums?.contains(album.id) == true
                    || album.artistReferences.contains { catalogIDs?.contains($0.id) == true }
            }
            if catalog.artistOwnerID == owner {
                subscribed = catalog.artists.filter { catalogIDs?.contains($0.id) != false }
            }
        }
        let trackAlbumIDs = identities.map { _ in Set(local.map(\.albumID) + online.map(\.albumID)) }
        let localAlbums = trackAlbumIDs.map { $0.compactMap(albumItem) }
            ?? songLibrary.albumIndex.items.filter { !deletedAlbums.ids.contains($0.id) }.map(withPinState)
        let downloadedAlbums = catalog.downloadedAlbums.filter { trackAlbumIDs?.contains($0.id) != false }
        return LibraryArtistCatalog.make(
            local: local,
            online: online,
            subscribed: subscribed,
            albums: collected + localAlbums + downloadedAlbums,
            owner: owner,
            preferences: artistPreferences,
            downloadedID: { catalog.downloadedOnlineSongID?($0) }
        )
    }

    private func libraryArtist(_ id: LibraryArtistIdentity) -> LibraryArtistEntry? {
        guard id.belongs(to: libraryArtistOwner) else { return nil }
        return libraryArtists(matching: [id]).first { $0.id == id }
    }

    private func toggleLibraryArtistFavorite(_ id: LibraryArtistIdentity) {
        guard let artist = libraryArtist(id) else { return }
        if case .catalog(_, .some) = id, let route = artist.id.onlineRoute {
            catalog.actions.toggleFavorite(route)
        } else {
            artistPreferences.toggleFavorite(id, owner: libraryArtistOwner)
            LibraryHaptics.success()
            toasts.show(artist.isFavorite ? .unfavorited : .favorited)
        }
    }

    private func playLibraryArtist(_ id: LibraryArtistIdentity, shuffled: Bool) -> Task<Void, Never>? {
        guard let artist = libraryArtist(id) else { return nil }
        if LibraryNetworkAccess.isOffline {
            let tracks = artist.songs.filter { player.canPlayOffline($0) }
            guard !tracks.isEmpty else { _ = LibraryNetworkAccess.allowOnlineAction(); return nil }
            player.requestPlay(tracks, from: artist.name, shuffled: shuffled)
            return nil
        }
        LibraryHaptics.impact()
        return Task { await loadAndPlayLibraryArtist(artist, shuffled: shuffled) }
    }

    private func loadAndPlayLibraryArtist(_ artist: LibraryArtistEntry, shuffled: Bool) async {
        let id = artist.id
        let session = catalog.activeArtistSession?()
        let ownedAlbums = artist.albums.filter { $0.sourceOwnerID != nil && $0.isFavorite }
        var loaded: [LibrarySongItem] = []
        var failure: String?
        if let load = catalog.loadAlbumSongs, session != nil, !ownedAlbums.isEmpty {
            var byIndex: [Int: [LibrarySongItem]] = [:]
            var lastError: String?
            let maxConcurrency = 4
            var next = 0
            var activeTasks: [Task<Void, Never>] = []
            while next < ownedAlbums.count {
                let batchEnd = min(next + maxConcurrency, ownedAlbums.count)
                activeTasks.removeAll(keepingCapacity: true)
                for idx in next..<batchEnd {
                    let album = ownedAlbums[idx]
                    activeTasks.append(Task { @MainActor in
                        do {
                            try Task.checkCancellation()
                            let tracks = try await load(album.id)
                            let matched = tracks.filter { track in
                                track.artistReferences.contains { $0.id == id.itemID }
                                    || (track.artistReferences.isEmpty && album.artistReferences.contains { $0.id == id.itemID })
                            }
                            byIndex[idx] = matched
                        } catch is CancellationError {
                            return
                        } catch {
                            lastError = error.localizedDescription
                        }
                    })
                }
                for task in activeTasks { await task.value }
                if Task.isCancelled { return }
                next = batchEnd
            }
            guard !Task.isCancelled, session == catalog.activeArtistSession?(), id.belongs(to: libraryArtistOwner) else { return }
            for idx in ownedAlbums.indices {
                if let tracks = byIndex[idx] { loaded.append(contentsOf: tracks) }
            }
            failure = lastError
        } else if !ownedAlbums.isEmpty {
            failure = "账户资料正在恢复，请稍后重试。"
        }
        guard !Task.isCancelled, let current = libraryArtist(id),
              ownedAlbums.isEmpty || session == catalog.activeArtistSession?() else { return }
        let currentAlbums = Set(current.albums.filter(\.isFavorite).map(\.id))
        var seen = Set<String>()
        let playable = (current.songs + loaded.filter { currentAlbums.contains($0.albumID) }).filter { track in
            let stableID = track.onlineSongID ?? catalog.downloadedOnlineSongID?(track.id)
            return track.unavailabilityReason == nil && seen.insert(stableID.map { "catalog-song:\($0)" } ?? track.id).inserted
        }
        guard !playable.isEmpty else {
            toasts.show(.error(failure ?? "该艺人在资料库中没有可播放的歌曲"))
            return
        }
        player.requestPlay(playable, from: current.name, shuffled: shuffled, givesFeedback: false)
        if failure != nil { toasts.show(.error("部分专辑未能读取，正在播放已可用的歌曲")) }
    }

    private func libraryArtistAlbum(_ id: LibraryArtistIdentity, albumID: String) -> CollectionDetail? {
        guard let artist = libraryArtist(id), let item = artist.albums.first(where: { $0.id == albumID }) else { return nil }
        let tracks = songs.filter { $0.albumID == albumID }.map(resolvingFavorite).sorted(by: LibrarySongItem.albumOrder)
        guard !tracks.isEmpty else { return nil }
        return .init(kind: .album, title: item.title, subtitle: item.subtitle,
                     caption: CollectionDetail.releaseYearCaption(item.year),
                     artwork: item.artwork, tint: Color(.systemBackground), albumBackdrop: item.albumBackdrop,
                     songs: tracks, route: .libraryArtistAlbum(id, albumID),
                     albumArtistRoute: albumArtistRoute(albumCredits: item.artistReferences, tracks: tracks))
    }
    func albumDetail(_ id: String) -> CollectionDetail? {
        let orderedSongs = albumSongs(id)
        guard let album = albumItem(id) else { return nil }
        return CollectionDetail(kind: .album, title: album.title, subtitle: album.subtitle,
            caption: CollectionDetail.releaseYearCaption(album.year),
            artwork: album.artwork, tint: Color(.systemBackground), albumBackdrop: album.albumBackdrop, isFavorite: favoriteAlbums.ids.contains(id),
            isPinned: pinnedAlbums.ids.contains(id), songs: orderedSongs, route: .album(id),
            albumArtistRoute: albumArtistRoute(albumCredits: album.artistReferences, tracks: orderedSongs))
    }

    func albumArtistRoute(albumCredits: [LibraryArtistReference] = [], tracks: [LibrarySongItem]) -> LibraryRoute? {
        artistPreferences.primaryAlbumArtist(albumCredits: albumCredits, tracks: tracks, owner: libraryArtistOwner)
            .map(LibraryRoute.libraryArtist)
    }
    func playlistDetail(_ id: String) -> CollectionDetail? {
        guard let playlist = playlistLibrary.playlist(id) else { return nil }
        return CollectionDetail(kind: .playlist, title: playlist.title, subtitle: nil, caption: nil,
            artwork: playlist.artwork, tint: Color(.systemBackground), isFavorite: playlist.isFavorite,
            isPinned: playlist.isPinned, songs: id == "favorites" ? favorites : playlistLibrary.songs(in: id), route: .playlist(id))
    }
    func songAlbumPreview(_ song: LibrarySongItem, route: LibraryRoute) -> LibraryNavigationPreview? {
        guard case .album(let id) = route else { return nil }
        let online = CatalogRouteIdentity.isCatalogID(id)
        if let owner = song.onlineOwnerID, owner != (playbackAccountID ?? "search-guest") { return nil }
        let album: LibraryShelfItem?
        if online {
            album = catalog.cachedAlbumItem?(id) ?? catalog.albums.first {
                $0.id == id && $0.sourceOwnerID == playbackAccountID
            }
        } else {
            album = albumItem(id)
        }
        let songCover: Artwork
        if let url = song.artworkURL, url.isFileURL { songCover = .file(url) }
        else { songCover = song.artwork }
        let cover = album.flatMap { $0.artwork == .missing ? nil : $0.artwork } ?? songCover
        let color = album?.albumBackdrop ?? LocalArtworkImages.cachedBackdrop(for: cover)
            ?? song.artworkBackdrop ?? LocalArtworkImages.cachedBackdrop(for: songCover)
        var preview = LibraryNavigationPreview(route: route, ownerID: online ? playbackAccountID : nil,
            title: album?.title ?? song.album, subtitle: album?.subtitle ?? (song.albumArtist.isEmpty ? song.artist : song.albumArtist),
            artwork: cover, albumBackdrop: color)
        preview.requiresMatchingAccount = online
        return preview
    }

    func resolvingFavorite(_ song: LibrarySongItem) -> LibrarySongItem {
        if let favorite = favoriteForAccountSong?(song) { return favorite.applying(to: song) }
        guard let owner = song.onlineOwnerID, owner == playbackAccountID, player.hasCurrent,
              player.current.id == song.id, player.current.unavailabilityReason == nil else { return song }
        return OnlineSongFavorite(isFavorite: player.current.isFavorite, addedAt: player.current.favoriteAddedAt).applying(to: song)
    }

    private func playerNavigationSong(id: String) -> LibrarySongItem? {
        if let indexed = song(id: id) { return indexed }
        let current = player.current
        guard player.hasCurrent, current.id == id, current.unavailabilityReason == nil,
              let owner = current.onlineOwnerID, owner == playbackAccountID else { return nil }
        return current
    }

    private func localArtistRoutes(for song: LibrarySongItem) -> [(name: String, route: LibraryRoute)] {
        guard !song.isOnline else { return [] }
        // The navigation lookup already confirmed this track is visible in the local library.
        // Its registered credits are sufficient when the artist catalog would use the same credits.
        let usesLocalCredits = song.artistReferences.isEmpty
        var seen = Set<LibraryArtistIdentity>()
        var candidates: [(name: String, identity: LibraryArtistIdentity)] = []
        for credit in LibraryArtistPreferences.localCredits(for: song) {
            guard let identity = artistPreferences.localIdentity(for: credit),
                  seen.insert(identity).inserted else { continue }
            candidates.append((credit, identity))
        }
        guard !candidates.isEmpty else { return [] }
        if usesLocalCredits {
            return candidates.map { ($0.name, .libraryArtist($0.identity)) }
        }
        let present = Set(libraryArtists(matching: Set(candidates.map(\.identity))).map(\.id))
        return candidates.compactMap { present.contains($0.identity) ? ($0.name, .libraryArtist($0.identity)) : nil }
    }

    func playerActions(navigate: @escaping (LibraryRoute, LibraryNavigationPreview?) -> Void,
                       openAudioQualitySettings: (() -> Void)?) -> PlayerActions {
        let openRoute: (LibraryRoute) -> Void = { navigate($0, nil) }
        return PlayerActions(
            isFavorite: { id in self.playerNavigationSong(id: id).map(self.resolvingFavorite)?.isFavorite == true },
            toggleFavorite: { id in
                guard let song = self.playerNavigationSong(id: id) else {
                    if OnlineSongIdentity.hasReservedPrefix(id), LibraryNetworkAccess.allowOnlineAction() {
                        self.toasts.show(.error("请登录原网易云账号后重试"))
                    }
                    return
                }
                self.songLibrary.setFavorite(id, !self.resolvingFavorite(song).isFavorite)
            },
            addToPlaylist: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                if let prepareSongForLibraryAction = self.prepareSongForLibraryAction {
                    guard let prepared = prepareSongForLibraryAction(song) else { return }
                    self.playlistLibrary.pendingAddition = .init(songs: [prepared])
                } else { self.playlistLibrary.pendingAddition = .init(songs: [song]) }
            },
            openAlbum: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                self.songActions.openAlbum(song) { route in navigate(route, self.songAlbumPreview(song, route: route)) }
            },
            openArtist: { id in
                guard let song = self.playerNavigationSong(id: id) else { return }
                if let ref = song.artistReferences.first { openRoute(.artist(ref.id)) }
                else if song.isNeteaseCatalogSong || self.catalog.downloadedOnlineSongID?(id) != nil { self.catalog.openSongArtist?(song, nil, openRoute) }
                else if let route = self.localArtistRoutes(for: song).first?.route { openRoute(route) }
            }, artistNames: { id in
                guard let song = self.playerNavigationSong(id: id) else { return [] }
                let refs = song.artistReferences.map(\.name)
                if !refs.isEmpty { return refs }
                if song.isNeteaseCatalogSong || self.catalog.downloadedOnlineSongID?(id) != nil {
                    return song.artist.isEmpty ? [] : [song.artist]
                }
                return self.localArtistRoutes(for: song).map(\.name)
            }, openNamedArtist: { id, name in
                guard let song = self.playerNavigationSong(id: id) else { return }
                if let ref = song.artistReferences.first(where: { $0.name == name }) { openRoute(.artist(ref.id)) }
                else if song.isNeteaseCatalogSong || self.catalog.downloadedOnlineSongID?(id) != nil { self.catalog.openSongArtist?(song, name, openRoute) }
                else if let route = self.localArtistRoutes(for: song).first(where: { $0.name == name })?.route { openRoute(route) }
            }, prepareFavoriteFeedback: { LibraryHaptics.prepareSuccess() }, feedback: { LibraryHaptics.success() }, notify: { self.toasts.show(LibraryToast($0)) }, completesFavoriteSynchronously: { id in
                guard let song = self.song(id: id) else { return false }
                return !self.favoriteRequiresAccount(song)
            }, audioQuality: { id in
                guard self.player.hasCurrent, self.player.current.id == id else { return nil }
                if !self.player.current.isOnline {
                    return PlayerAudioQuality.localFile(self.runtime.root.appending(path: id))
                }
                guard let value = self.player.actualQuality,
                      let quality = NeteaseMusicQuality(rawValue: value) else { return nil }
                let kind: PlayerAudioQuality.Kind = switch quality {
                    case .standard: .standard
                    case .high: .high
                    case .lossless: .lossless
                    case .hiRes: .hiRes
                }
                return PlayerAudioQuality(title: quality.title, kind: kind)
            }, openAudioQualitySettings: openAudioQualitySettings)
    }

    private func collection(_ route: LibraryRoute) -> (title: String, songs: [LibrarySongItem])? {
        switch route {
        case .album(let id): albumDetail(id).map { ($0.title, $0.songs) }
        case .playlist(let id): playlistDetail(id).map { ($0.title, $0.songs) }
        case .artist(let id): (id, songs.filter { $0.albumArtist == id })
        case .libraryArtistAlbum(let artist, let album): libraryArtistAlbum(artist, albumID: album).map { ($0.title, $0.songs) }
        default: nil
        }
    }

    func playbackCollection(_ route: LibraryRoute) -> PlaybackCollectionReference? {
        switch route {
        case .album(let id):
            guard let detail = albumDetail(id) else { return nil }
            return .init(kind: .localAlbum, id: id, ownerID: nil, title: detail.title)
        case .playlist(let id), .downloadedPlaylist(let id):
            guard let item = playlistLibrary.playlist(id) else { return nil }
            if item.isSystem { return .init(kind: .favorites, id: id, ownerID: playbackAccountID, title: item.title) }
            return .init(kind: item.sourceOwnerID == nil ? .localPlaylist : .onlinePlaylist,
                         id: id, ownerID: item.sourceOwnerID, title: item.title)
        default: return nil
        }
    }

    private func withCollection(_ route: LibraryRoute, beforeLoading: () -> Void = {},
                                perform: @escaping @MainActor ((title: String, songs: [LibrarySongItem])) -> Void) {
        guard let current = collection(route) else { return }
        guard case .playlist(let id) = route, let item = playlistLibrary.playlist(id),
              !item.isDownloadedSnapshot,
              item.sourceOwnerID != nil || playlistLibrary.onlineHasMore.contains(id) || (item.isSystem && playbackAccountID != nil),
              !playlistLibrary.loadedOnlinePlaylistIDs.contains(id) || playlistLibrary.onlineHasMore.contains(id) else {
            perform(current)
            return
        }
        if LibraryNetworkAccess.isOffline {
            let available = current.songs.filter { player.canPlayOffline($0) }
            guard !available.isEmpty else {
                _ = LibraryNetworkAccess.allowOnlineAction()
                return
            }
            perform((current.title, available))
            return
        }
        let owner = item.sourceOwnerID
        let accountID = playbackAccountID
        let complete = playlistLibrary.completeOnlinePlaylist
        let load = playlistLibrary.loadOnlinePlaylist
        guard complete != nil || load != nil else {
            toasts.show(.error("请登录网易云账号后重试"))
            return
        }
        beforeLoading()
        Task {
            let completed: Bool
            if let complete { completed = await complete(id) }
            else {
                await load?(id)
                completed = playlistLibrary.loadedOnlinePlaylistIDs.contains(id)
            }
            guard !Task.isCancelled, playlistLibrary.playlist(id)?.sourceOwnerID == owner,
                  playbackAccountID == accountID else { return }
            if let error = playlistLibrary.onlineErrors[id] {
                toasts.show(.error(error))
                return
            }
            guard completed, !playlistLibrary.onlineHasMore.contains(id),
                  !playlistLibrary.loadingPlaylistIDs.contains(id), let value = collection(route) else {
                toasts.show(.error("播放列表尚未完整加载，请重试"))
                return
            }
            perform(value)
        }
    }

    var menuActions: CollectionMenuActions {
        CollectionMenuActions(
            play: { route, shuffled in
                if self.catalog.handles(route) { self.catalog.actions.play(route, shuffled); return }
                var acknowledged = false
                self.withCollection(route, beforeLoading: {
                    LibraryHaptics.impact()
                    acknowledged = true
                }) { collection in
                    self.player.requestPlay(collection.songs, from: collection.title, shuffled: shuffled,
                                            collection: self.playbackCollection(route), givesFeedback: !acknowledged)
                }
            },
            playNext: { route in
                if self.catalog.handles(route) { self.catalog.actions.playNext(route); return }
                self.withCollection(route) { collection in
                    guard !collection.songs.isEmpty else { return }
                    self.player.insertNext(collection.songs)
                    self.toasts.show(.playingNext)
                }
            },
            playLater: { route in
                if self.catalog.handles(route) { self.catalog.actions.playLater(route); return }
                self.withCollection(route) { collection in
                    guard !collection.songs.isEmpty else { return }
                    self.player.appendLater(collection.songs)
                    self.toasts.show(.addedToQueue)
                }
            },
            toggleFavorite: { route in
                if self.catalog.handles(route) { self.catalog.actions.toggleFavorite(route); return }
                switch route {
                case .playlist(let id):
                    self.playlistLibrary.toggleFavorite(id)
                case .album(let id): self.favoriteAlbums.toggle(id)
                case .artist(let id): self.favoriteArtists.toggle(id)
                case .libraryArtist(let id): self.toggleLibraryArtistFavorite(id)
                default: break
                }
            },
            usesHostDeletionConfirmation: { route in
                guard case .playlist(let id) = route else { return false }
                return self.playlistLibrary.playlist(id)?.isAccountEditable == true
            },
            usesManagedCollectionActions: CatalogRouteIdentity.isCatalogID,
            togglePin: { route in
                switch route {
                case .playlist(let id):
                    self.playlistLibrary.togglePin(id)
                case .album(let id): self.pinnedAlbums.toggle(id)
                case .libraryArtist(let id):
                    guard let artist = self.libraryArtist(id) else { return }
                    self.artistPreferences.togglePin(id, name: artist.name, owner: self.libraryArtistOwner)
                default: break
                }
            },
            addToPlaylist: { route in
                if self.catalog.handles(route) { self.catalog.actions.addToPlaylist(route); return }
                self.withCollection(route) { collection in
                    self.playlistLibrary.pendingAddition = .init(songs: collection.songs)
                }
            },
            playbackSource: { self.player.isPlaying ? self.player.sourceTitle : nil },
            requestMove: { self.playlistLibrary.pendingMove = self.playlistLibrary.playlist($0) },
            showsPlaylistEditingActions: { id in
                if self.playlistLibrary.canDeleteDownloaded(id) { return false }
                if case .account = PlaylistRouteIdentity(id) { return self.playlistLibrary.playlist(id)?.isAccountEditable == true }
                return true
            },
            canDelete: { route in
                if self.catalog.handles(route) { return false }
                return switch route {
                case .playlist(let id): self.playlistLibrary.playlist(id)?.isAccountEditable == true || self.playlistLibrary.canDelete(id) || self.playlistLibrary.canUnsubscribe(id) || self.playlistLibrary.canDeleteDownloaded(id)
                case .album: true
                default: false
                }
            },
            isDownloaded: { route in
                if let value = self.collectionDownloads.downloadedState?(route) { return value }
                if case .album(let id) = route { return self.isAlbumDownloaded(id) }
                return false
            },
            edit: { route in
                guard case .playlist(let id) = route else { return }
                self.playlistLibrary.pendingEdit = self.playlistLibrary.playlist(id)
            },
            requestDelete: { route in
                guard case .playlist(let id) = route else { return }
                self.playlistLibrary.pendingDeletion = self.playlistLibrary.playlists.first { $0.id == id }
            },
            delete: { route in
                switch route {
                case .playlist(let id):
                    if !self.playlistLibrary.canUnsubscribe(id) { LibraryHaptics.mediumImpact() }
                    if self.playlistLibrary.playlist(id)?.isAccountEditable == true {
                        self.playlistLibrary.pendingDeletion = self.playlistLibrary.playlist(id)
                    } else { self.playlistLibrary.deletePlaylist(id) }
                case .album(let id):
                    LibraryHaptics.mediumImpact()
                    let removed = self.albumSongs(id)
                    self.deletedAlbums.insert(id)
                    self.removeDeletedSongReferences(removed)
                    self.pinnedAlbums.remove(id)
                default: break
                }
            },
            notify: { self.toasts.show($0) },
            defersQueueNotice: true,
            removeDownload: { route in
                if self.collectionDownloads.remove?(route) == true { return }
                if case .album(let id) = route { self.downloads.requestRemoval(self.albumSongs(id)) }
            },
            download: { route in
                if self.collectionDownloads.download?(route) == true { return }
                if case .album(let id) = route { self.downloads.download(self.albumSongs(id)) }
            },
            canDownload: { self.collectionDownloads.canDownload?($0) ?? false },
            canRemoveDownload: { self.collectionDownloads.canRemoveDownload?($0) ?? false },
            stopDownload: { route in
                if case .album(let id) = route, !CatalogRouteIdentity.isCatalogID(id) {
                    self.downloads.stop(self.albumSongs(id))
                } else {
                    self.collectionDownloads.stop?(route)
                }
            },
            downloads: downloads
        )
    }

    private func favoriteRequiresAccount(_ song: LibrarySongItem) -> Bool {
        song.isOnline || song.displaySource.isCatalogGuest || catalog.downloadedOnlineSongID?(song.id) != nil
    }

    private var songActions: SongMenuActions {
        SongMenuActions(
            downloads: downloads,
            play: { songs, index, source in self.player.requestPlay(songs, startingAt: index, from: source, givesFeedback: false) },
            playNext: { self.player.insertNext([$0]) },
            toggleFavorite: { self.songLibrary.setFavorite($0.id, !self.resolvingFavorite($0).isFavorite) },
            removeFromFavorites: { self.songLibrary.setFavorite($0.id, false) },
            togglePin: { self.songLibrary.togglePin($0.id) },
            addToPlaylist: { song in
                if let prepareSongForLibraryAction = self.prepareSongForLibraryAction {
                    guard let prepared = prepareSongForLibraryAction(song) else { return }
                    self.playlistLibrary.pendingAddition = .init(songs: [prepared])
                } else { self.playlistLibrary.pendingAddition = .init(songs: [song]) }
            },
            playLater: { self.player.appendLater([$0]) },
            delete: { song in
                self.songLibrary.delete(song.id)
                self.removeDeletedSongReferences([song])
            },
            playbackSource: { self.player.isPlaying ? self.player.sourceTitle : nil },
            albumPreview: songAlbumPreview,
            openAlbum: { song, open in
                if song.onlineAlbumID != nil { open(.album(song.albumID)) }
                else if song.isNeteaseCatalogSong || self.catalog.downloadedOnlineSongID?(song.id) != nil { self.catalog.openSongAlbum?(song, open) }
                else { open(.album(song.albumID)) }
            },
            openArtist: { song, open in
                if let ref = song.artistReferences.first { open(.artist(ref.id)) }
                else if song.isNeteaseCatalogSong || self.catalog.downloadedOnlineSongID?(song.id) != nil { self.catalog.openSongArtist?(song, nil, open) }
            },
            notify: { self.toasts.show($0) },
            isAsynchronousFavorite: favoriteRequiresAccount
        )
    }

    private func removeDeletedSongReferences(_ songs: [LibrarySongItem]) {
        let local = Set(songs.filter { !favoriteRequiresAccount($0) }.map(\.id))
        playlistLibrary.removeSongsEverywhere(Set(songs.map(\.id)), removingLocalAnchors: local)
    }

    func songActions(for route: LibraryRoute) -> SongMenuActions {
        var actions = songActions
        actions.play = { songs, index, source in
            self.player.requestPlay(songs, startingAt: index, from: source, collection: self.playbackCollection(route), givesFeedback: false)
        }
        actions.playAfterPreparation = actions.play
        switch route {
        case .downloadedAlbum, .downloadedPlaylist, .downloadedCategory(.songs):
            actions.openAlbum = { song, open in
                guard self.downloadedAlbumDetail(song.albumID) != nil else { return }
                open(.downloadedAlbum(song.albumID))
            }
            actions.openArtist = { song, open in
                if let artist = self.downloadedArtists.first(where: { entry in entry.songs.contains { $0.id == song.id } }) {
                    open(.downloadedArtist(artist.id))
                }
            }
            actions.albumPreview = { _, route in
                guard case .downloadedAlbum(let id) = route, let detail = self.downloadedAlbumDetail(id) else { return nil }
                return LibraryNavigationPreview(route: route, ownerID: nil, title: detail.title, subtitle: detail.subtitle,
                                                artwork: detail.artwork, albumBackdrop: detail.albumBackdrop)
            }
        default: break
        }
        return actions
    }

    var app: some View {
        let playableOffline = player.hasOfflineCurrentSong || (player.hasCurrent && !player.current.isOnline)
        let showRestoredTrack = runtime.isInitialPresentationReady && (runtime.isInitialPlaybackReady || playableOffline)
        return AppShell(library: { [self] in
            LocalLibraryHome(container: self)
        }, detailDestination: { AnyView(LocalDestination(container: self, route: $0)) }, nowPlaying: player, playlistLibrary: playlistLibrary, toasts: toasts,
           referencePlayer: referencePlayer, referenceLibrary: referenceLibrary, makePlayerActions: playerActions,
           isInitialContentReady: showRestoredTrack, libraryRuntime: runtime, libraryPath: launchPath,
           isPlayerPresented: ["nowplaying", "paused", "queue"].contains(launchPage),
           playlistEditorSongs: { self.allSongs })
        .environment(\.frontAMPlaylistEditorInitialText, playlistEditorInitialText)
        .environment(\.libraryDownloads, downloads)
        .environment(\.collectionMenuActions, menuActions)
        .environment(\.songMenuActions, songActions)
        .environment(\.songRowPlayback, player)
        .environment(\.musicPickerSource, musicPickerSource)
    }

    private var playlistEditorInitialText: (title: String, description: String)? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-mockDescription"), index + 1 < arguments.count {
            return ("2", arguments[index + 1])
        }
        #endif
        return nil
    }

    func playSongs(_ songs: [LibrarySongItem], shuffled: Bool) {
        player.requestPlay(songs, from: "歌曲", shuffled: shuffled)
    }

    func playAlbums(_ ids: [String], shuffled: Bool) {
        if LibraryNetworkAccess.isOffline, ids.contains(where: CatalogRouteIdentity.isCatalogID) {
            let albums = Set(ids)
            let tracks = songs.filter { albums.contains($0.albumID) }.sorted(by: LibrarySongItem.albumOrder)
            guard !tracks.isEmpty else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
            player.requestPlay(tracks, from: "专辑", shuffled: shuffled)
            return
        }
        if ids.contains(where: CatalogRouteIdentity.isCatalogID) {
            LibraryHaptics.impact()
            Task {
                do {
                    var songs: [LibrarySongItem] = []
                    for id in ids {
                        if CatalogRouteIdentity.isCatalogID(id), let load = catalog.loadAlbumSongs { songs += try await load(id) }
                        else { songs += albumDetail(id)?.songs ?? [] }
                    }
                    player.requestPlay(songs, from: "专辑", shuffled: shuffled, givesFeedback: false)
                } catch is CancellationError { } catch { toasts.show(.error(error.localizedDescription)) }
            }
            return
        }
        let tracks = ids.flatMap { albumDetail($0)?.songs ?? [] }
        player.requestPlay(tracks, from: "专辑", shuffled: shuffled)
    }

    @ViewBuilder fileprivate func destination(_ route: LibraryRoute) -> some View {
        switch route {
        case .category(.downloaded):
            DownloadedLibraryView(albums: downloadedAlbumRows, storageError: downloads.storageRestoreError,
                                  retryStorage: downloads.retryStorageRestore.map { retry in { Task { await retry() } } })
                .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedCategory(.songs):
            SongsListView(songs: downloadedSongs, playAll: playSongs)
                .environment(\.songMenuActions, songActions(for: route))
        case .downloadedCategory(.albums):
            AlbumsGridView(albums: downloadedAlbumRows, playAll: { ids, shuffled in
                let tracks = self.downloadedAlbumSongs(ids)
                self.player.requestPlay(tracks, from: "专辑", shuffled: shuffled)
            })
            .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedCategory(.artists):
            ArtistsListView(artists: downloadedArtists, downloadedOnly: true)
        case .downloadedCategory(.playlists):
            PlaylistsListView(library: playlistLibrary, downloadedItems: downloadedPlaylists)
                .environment(\.collectionMenuActions, downloadedMenuActions)
        case .downloadedAlbum(let id):
            if let detail = downloadedAlbumDetail(id) {
                CollectionDetailView(detail: detail)
                    .environment(\.collectionMenuActions, downloadedMenuActions)
            } else { ContentUnavailableView("专辑已不可用", systemImage: "square.stack") }
        case .downloadedPlaylist(let id):
            let tracks = downloadedPlaylistSongs(id)
            RadarPlaylistDetailScope(
                playlistID: id,
                library: playlistLibrary,
                fallbackTheme: nil,
                disabled: false
            ) {
                PlaylistDetailView(playlistID: id, library: self.playlistLibrary, songs: [],
                                   loadsOnlineDetailOnAppearance: false, downloadedTracks: tracks)
                    .environment(\.collectionMenuActions, self.downloadedMenuActions)
            }
        case .downloadedArtist(let id):
            if let artist = downloadedArtists.first(where: { $0.id == id }) {
                LibraryArtistDetailView(artist: artist, beginPlay: { shuffled in
                    self.player.requestPlay(artist.songs, from: artist.name, shuffled: shuffled)
                    return nil
                }, downloadedOnly: true)
                    .environment(\.collectionMenuActions, downloadedMenuActions)
            } else { ContentUnavailableView("艺人已不可用", systemImage: "music.microphone") }
        case .downloadedCategory(.downloaded): EmptyView()
        case .category(.songs): SongsListView(songs: songs, playAll: playSongs)
        case .category(.albums): AlbumsGridView(albums: albums.map(withPinState), playAll: playAlbums)
        case .category(.artists): ArtistsListView(artists: libraryArtists)
        case .category(.playlists): PlaylistsListView(library: playlistLibrary)
        case .playlistFolder(let id): PlaylistsListView(library: playlistLibrary, folderID: id)
        case .album(let id): albumDetail(id).map { CollectionDetailView(detail: $0) }
        case .libraryArtist(let id):
            if let artist = libraryArtist(id) {
                LibraryArtistDetailView(artist: artist, beginPlay: { self.playLibraryArtist(id, shuffled: $0) },
                    isCatalogAlbum: { CatalogRouteIdentity.parseAlbumID($0) != nil })
            } else {
                ContentUnavailableView("艺人已不可用", systemImage: "music.microphone")
            }
        case .libraryArtistAlbum(let artist, let id):
            if let detail = libraryArtistAlbum(artist, albumID: id) {
                CollectionDetailView(detail: detail)
            } else {
                ContentUnavailableView("专辑已不可用", systemImage: "square.stack")
            }
        case .playlist(let id):
            if id == "favorites" { LocalFavoritesDetail(container: self) }
            else {
                RadarPlaylistDetailScope(
                    playlistID: id,
                    library: playlistLibrary,
                    fallbackTheme: nil,
                    disabled: false
                ) {
                    PlaylistDetailView(playlistID: id, library: self.playlistLibrary, songs: [], availableSongs: { self.allSongs },
                                       prepareAddition: { present in
                        self.withCollection(.playlist(id)) { present($0.songs) }
                    })
                }
            }
        case .artist, .artistSection, .searchCategory: EmptyView()
        }
    }

    private var launchPage: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-mockPage"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private var launchPath: [LibraryRoute] {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "-catalogArtist"), args.indices.contains(index + 1), Int64(args[index + 1]) != nil { return [.artist(CatalogRouteIdentity.artistID(args[index + 1]))] }
        #endif
        guard let page = launchPage else { return [] }
        let pages: [String: [LibraryRoute]] = [
            "downloaded": [.category(.downloaded)],
            "songs": [.category(.songs)], "albums": [.category(.albums)], "artists": [.category(.artists)],
            "playlists": [.category(.playlists)], "album": [.category(.albums), .album("-斩断-")],
            "album-light": [.category(.albums), .album("月光入侵计划")],
            "album-night": [.category(.albums), .album("夜语花")],
            "playlist": [.category(.playlists), .playlist("test")],
            "favorites": [.category(.playlists), .playlist("favorites")],
            "folder": [.category(.playlists), .playlistFolder("111")],
        ]
        return pages[page] ?? []
    }


}

struct LocalLibraryHome: View {
    var container: AppContainer = .shared
    var body: some View {
        LibraryStartupContent(runtime: container.runtime) {
            LibraryHomeView(pinned: container.pinned, recentlyAdded: container.recentlyAdded,
                            playlistLibrary: container.playlistLibrary,
                            reorderPinned: container.reorderPinned,
                            playSong: container.playLibrarySong,
                            songForMenu: container.songForMenu)
                #if DEBUG
                .navigationDiagnostics("library")
                #endif
                .alert("资料库状态", isPresented: Binding(
                    get: { container.runtime.pendingStatus != nil },
                    set: { if !$0 { container.runtime.acknowledgeStatus() } }
                ), presenting: container.runtime.pendingStatus) { _ in
                    Button("好", role: .cancel) {}
                } message: { status in
                    Text(status)
                }
                .safeAreaInset(edge: .bottom) {
                    if let error = container.playlistLibrary.persistenceError {
                        LibraryStatusMessage(message: error, title: "保存状态", isError: true)
                    }
                }
        }
    }
}

private struct LocalDestination: View {
    var container: AppContainer = .shared
    let route: LibraryRoute
    @Environment(\.libraryZoomNamespace) private var zoomNamespace

    @ViewBuilder var body: some View {
        switch route {
        case .album, .playlist, .downloadedAlbum, .downloadedPlaylist:
            container.destination(route)
                .environment(\.songMenuActions, container.songActions(for: route))
                #if DEBUG
                .navigationDiagnostics(route.diagnosticPage)
                #endif
                .libraryZoomTransition(route, in: zoomNamespace)
        default:
            container.destination(route)
                #if DEBUG
                .navigationDiagnostics(route.diagnosticPage)
                #endif
        }
    }
}

struct LocalFavoritesDetail: View {
    var container: AppContainer = .shared
    @Environment(NeteaseAccount.self) private var account

    private struct LoadRequest: Equatable {
        let revision: UUID
        let playlistID: Int64
    }

    private var loadRequest: LoadRequest? {
        guard account.hasRestored, let music = account.music, music.userID != nil,
              let favorites = music.playlists.first(where: \.isFavorites) else { return nil }
        return LoadRequest(revision: music.sessionRevision, playlistID: favorites.id)
    }

    private static let updatedRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh-Hans")
        formatter.dateTimeStyle = .named
        return formatter
    }()

    /// 取本地最近一次加星与网易云喜欢歌单更新时间中较新者;两者都没有时返回 nil。
    static func updatedCaption(local: Date?, online: Date?, now: Date = .now) -> String? {
        guard let latest = [local, online].compactMap({ $0 }).max() else { return nil }
        guard now.timeIntervalSince(latest) >= 3600 else { return "刚刚更新" }
        return updatedRelativeFormatter.localizedString(for: latest, relativeTo: now) + "更新"
    }

    private func headed(_ detail: CollectionDetail) -> CollectionDetail {
        var detail = detail
        detail.subtitle = account.profile?.nickname ?? "我"
        detail.caption = Self.updatedCaption(
            local: container.songLibrary.favoriteSongs.first?.favoriteAddedAt,
            online: account.music?.playlists.first(where: \.isFavorites)?.updateTime)
        return detail
    }

    var body: some View {
        if let detail = container.playlistDetail("favorites").map(headed) {
            let library = container.playlistLibrary
            let request = loadRequest
            let awaitingOnlineDetail = request.map { request in
                !library.hasReceivedPlaylistDetail(for: "favorites")
                    && account.music?.playlistErrors[request.playlistID] == nil
                    && account.music?.error == nil
            } ?? false
            let awaitingDetail = detail.songs.isEmpty
                && (!container.runtime.isInitialLibraryReady || awaitingOnlineDetail)
            let loadError = request.flatMap { account.music?.playlistErrors[$0.playlistID] }
                ?? (detail.songs.isEmpty ? account.music?.error : nil)
            CollectionDetailView(
                detail: detail,
                awaitingDetail: awaitingDetail,
                loadError: loadError,
                retry: loadError.map { _ in
                    {
                        Task {
                            if let request, let music = account.music, music.sessionRevision == request.revision {
                                await library.loadOnlinePlaylist?("favorites")
                            } else { await loadFavorites(force: true) }
                        }
                    }
                },
                hasMoreSongs: library.onlineHasMore.contains("favorites"),
                totalSongCount: library.onlineTrackCounts["favorites"],
                onReachedEnd: {
                    guard let request, container.playlistLibrary.onlineHasMore.contains("favorites"),
                          account.music?.playlistErrors[request.playlistID] == nil,
                          account.music?.loadingPlaylists.contains(request.playlistID) == false else { return }
                    Task { await container.playlistLibrary.loadMoreOnlinePlaylist?("favorites") }
                },
                onPrepareCompleteCollection: {
                    _ = await container.playlistLibrary.prepareCompleteCollection("favorites")
                }
            )
                .task(id: request) {
                    guard request != nil else { return }
                    await loadFavorites()
                }
                .refreshable { await loadFavorites(force: true) }
        }
    }

    private func loadFavorites(force: Bool = false) async {
        guard let music = account.music else { return }
        let revision = music.sessionRevision
        await music.loadFavoritesPreview(force: force)
        guard revision == music.sessionRevision, !Task.isCancelled else { return }
        let playlistError = music.playlists.first(where: \.isFavorites).flatMap { music.playlistErrors[$0.id] }
        if let message = playlistError ?? music.error { container.toasts.show(.error(message)) }
    }
}

extension PinnedOrderID {
    init?(route: LibraryRoute) {
        switch route {
        case .playlist(let id): self.init(kind: .playlist, id: id)
        case .album(let id): self.init(kind: .album, id: id)
        case .libraryArtist(let artist):
            let owner: String? = if case .catalog(_, let owner) = artist { owner } else { nil }
            self.init(kind: .artist, id: artist.itemID, ownerID: owner)
        default: return nil
        }
    }
}
