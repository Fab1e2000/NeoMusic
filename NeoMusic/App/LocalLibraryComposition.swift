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

    /// 资料库“歌曲”页聚合：本地歌曲 + 喜爱歌曲 + 当前账号/本地播放列表中的歌曲（按在线 ID 去重）。
    var librarySongs: [LibrarySongItem] {
        let owner = libraryArtistOwner
        let local = songs
        let recentAdditions = playlistLibrary.recentlyAddedSongs()
        var seen = Set<String>()
        var seenOnlineIDs = Set<Int64>()
        var result: [LibrarySongItem] = []

        func appendSong(_ raw: LibrarySongItem, fallbackAddedAt: Date? = nil) {
            var song = visibleLibrarySong(id: raw.id) ?? raw
            if song.isOnline {
                let wrongOwner = owner == nil || (song.onlineOwnerID != nil && song.onlineOwnerID != owner)
                if wrongOwner || song.unavailabilityReason != nil {
                    if let offline = downloadedSong(for: song),
                       offline.unavailabilityReason == nil,
                       !deletedAlbums.ids.contains(offline.albumID) {
                        song = offline
                    } else {
                        return
                    }
                }
            } else if song.unavailabilityReason != nil || deletedAlbums.ids.contains(song.albumID) {
                return
            }
            if song.addedOrder == 0 {
                let dates = [
                    song.favoriteAddedAt,
                    recentAdditions[song.id]?.addedAt,
                    recentAdditions[raw.id]?.addedAt,
                    fallbackAddedAt
                ].compactMap { $0 }
                if let latest = dates.max() {
                    song.addedOrder = LibraryRecentAdditions.addedOrder(for: latest)
                }
            }
            if let onlineID = song.onlineSongID ?? favoriteSourceSongID(for: song.id) {
                guard seenOnlineIDs.insert(onlineID).inserted else { return }
            }
            guard seen.insert(song.id).inserted else { return }
            result.append(song)
        }

        for song in favorites {
            appendSong(song, fallbackAddedAt: song.favoriteAddedAt)
        }
        for playlist in playlistLibrary.playlists where !playlist.isSystem && !playlist.isDownloadedSnapshot
            && (playlist.sourceOwnerID == nil || playlist.sourceOwnerID == owner) {
            for track in playlistLibrary.songs(in: playlist.id) {
                appendSong(track, fallbackAddedAt: playlist.addedAt)
            }
        }
        for song in local {
            appendSong(song)
        }
        return result
    }

    func downloadedSong(for song: LibrarySongItem) -> LibrarySongItem? {
        guard let file = songLibrary.downloadedFileID?(song.id) else { return nil }
        return songLibrary.song(id: file)
    }

    func visibleLibrarySong(id: String) -> LibrarySongItem? {
        guard let song = songLibrary.song(id: id), song.isOnline || !deletedAlbums.ids.contains(song.albumID) else { return nil }
        return song
    }

    func favoriteSourceSongID(for id: String) -> Int64? {
        favoriteDownloadedSongID?(id) ?? catalog.downloadedOnlineSongID?(id)
    }

    var favorites: [LibrarySongItem] {
        Self.favoriteRows(online: songLibrary.onlineSongs, favorites: songLibrary.favoriteSongs,
                     downloadedSongID: { favoriteSourceSongID(for: $0) })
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

    func albumSongs(_ id: String) -> [LibrarySongItem] {
        guard !deletedAlbums.ids.contains(id) else { return [] }
        return songLibrary.albumIndex.songIDsByAlbum[id, default: []].compactMap { songLibrary.song(id: $0) }
    }

    func isAlbumDownloaded(_ id: String) -> Bool { !albumSongs(id).isEmpty }

    var albums: [LibraryShelfItem] {
        catalog.albums.map(withPinState)
            + songLibrary.albumIndex.items.filter { !deletedAlbums.ids.contains($0.id) }.map(withPinState)
    }

    func albumItem(_ id: String) -> LibraryShelfItem? {
        guard !deletedAlbums.ids.contains(id), let item = songLibrary.albumIndex.itemsByID[id] else { return nil }
        return withPinState(item)
    }

    func withPinState(_ album: LibraryShelfItem) -> LibraryShelfItem {
        var album = album
        album.isPinned = pinnedAlbums.ids.contains(album.id)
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
        visibleLibrarySong(id: id) ?? playlistLibrary.containedSong(id)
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

    var playlists: [LibraryPlaylistItem] { playlistLibrary.playlists }
    var artists: [LibraryArtistItem] { catalog.artists }
    var libraryArtistOwner: String? { catalog.activeArtistOwner?() }
    var libraryArtists: [LibraryArtistEntry] { libraryArtists(matching: nil) }

    func libraryArtists(matching identities: Set<LibraryArtistIdentity>?) -> [LibraryArtistEntry] {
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
            }.map(withPinState)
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

    func libraryArtist(_ id: LibraryArtistIdentity) -> LibraryArtistEntry? {
        guard id.belongs(to: libraryArtistOwner) else { return nil }
        return libraryArtists(matching: [id]).first { $0.id == id }
    }

    func toggleLibraryArtistFavorite(_ id: LibraryArtistIdentity) {
        guard let artist = libraryArtist(id) else { return }
        if case .catalog(_, .some) = id, let route = artist.id.onlineRoute {
            catalog.actions.toggleFavorite(route)
        } else {
            artistPreferences.toggleFavorite(id, owner: libraryArtistOwner)
            LibraryHaptics.success()
            toasts.show(artist.isFavorite ? .unfavorited : .favorited)
        }
    }

    func playLibraryArtist(_ id: LibraryArtistIdentity, shuffled: Bool) -> Task<Void, Never>? {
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
        let ownedAlbums = artist.albums.filter { $0.sourceOwnerID != nil && $0.isInLibrary }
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
        let currentAlbums = Set(current.albums.filter(\.isInLibrary).map(\.id))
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

    func libraryArtistAlbum(_ id: LibraryArtistIdentity, albumID: String) -> CollectionDetail? {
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
            artwork: album.artwork, tint: Color(.systemBackground), albumBackdrop: album.albumBackdrop,
            isInLibrary: true, isPinned: pinnedAlbums.ids.contains(id), songs: orderedSongs, route: .album(id),
            albumArtistRoute: albumArtistRoute(albumCredits: album.artistReferences, tracks: orderedSongs))
    }

    func albumArtistRoute(albumCredits: [LibraryArtistReference] = [], tracks: [LibrarySongItem]) -> LibraryRoute? {
        artistPreferences.primaryAlbumArtist(albumCredits: albumCredits, tracks: tracks, owner: libraryArtistOwner)
            .map(LibraryRoute.libraryArtist)
    }

    func playlistDetail(_ id: String) -> CollectionDetail? {
        guard let playlist = playlistLibrary.playlist(id) else { return nil }
        return CollectionDetail(kind: .playlist, title: playlist.title, subtitle: nil, caption: nil,
            artwork: playlist.artwork, tint: Color(.systemBackground),
            isInLibrary: true, isPinned: playlist.isPinned,
            songs: id == "favorites" ? favorites : playlistLibrary.songs(in: id), route: .playlist(id))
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
        guard let owner = song.onlineOwnerID, owner == playbackAccountID else { return song }
        if player.hasCurrent, player.current.id == song.id, player.current.unavailabilityReason == nil {
            return OnlineSongFavorite(isFavorite: player.current.isFavorite, addedAt: player.current.favoriteAddedAt).applying(to: song)
        }
        if let queued = player.occurrences.first(where: { $0.song.id == song.id && $0.song.unavailabilityReason == nil })?.song {
            return OnlineSongFavorite(isFavorite: queued.isFavorite, addedAt: queued.favoriteAddedAt).applying(to: song)
        }
        return song
    }

    func playerNavigationSong(id: String) -> LibrarySongItem? {
        if let indexed = visibleLibrarySong(id: id) { return indexed }
        let candidate: LibrarySongItem? = if player.hasCurrent, player.current.id == id {
            player.current
        } else if let queued = player.occurrences.first(where: { $0.song.id == id })?.song {
            queued
        } else {
            player.playbackHistory.first(where: { $0.song.id == id })?.song
        }
        guard let candidate, candidate.unavailabilityReason == nil else { return nil }
        if let owner = candidate.onlineOwnerID {
            guard owner == playbackAccountID || player.canPlayOffline(candidate) else { return nil }
        }
        return candidate
    }

    func localArtistRoutes(for song: LibrarySongItem) -> [(name: String, route: LibraryRoute)] {
        guard !song.isOnline else { return [] }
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
}
