import SwiftUI
import Observation

@MainActor @Observable final class ArtistMusicIntegration {
    private let account: NeteaseAccount
    private let container: AppContainer
    private let player: NowPlayingModel
    private let playlistLibrary: PlaylistLibrary
    var showsLogin = false
    private var connected = false
    @ObservationIgnored private var backdrops: [Int64: AlbumArtworkBackdrop] = [:]
    @ObservationIgnored private var backdropTasks: [Int64: Task<Void, Never>] = [:]
    @ObservationIgnored private var backdropSources: [Int64: URL] = [:]
    @ObservationIgnored private var artworkSongIDs: [URL: Set<Int64>] = [:]
    @ObservationIgnored private var artworkRoutes: [URL: Set<String>] = [:]
    @ObservationIgnored private var detailStates: [String: DetailState] = [:]
    @ObservationIgnored private var routeArtwork: [String: Set<URL>] = [:]
    @ObservationIgnored private var routeSongs: [String: [NeteaseMusicSong]] = [:]
    @ObservationIgnored private var songRoutes: [Int64: Set<String>] = [:]
    @ObservationIgnored private var routeArtists: [String: Set<Int64>] = [:]
    @ObservationIgnored private var routeAlbums: [String: Set<Int64>] = [:]
    @ObservationIgnored private var artistRoutes: [Int64: Set<String>] = [:]
    @ObservationIgnored private var albumRoutes: [Int64: Set<String>] = [:]
    @ObservationIgnored private var songValues: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored private var independentSongIDs: Set<Int64> = []
    @ObservationIgnored private var retainedUnroutedSongIDs: Set<Int64> = []
    @ObservationIgnored var onInspectOrphanCandidates: ((Int) -> Void)?
    private let projectionCache = OnlineSongProjectionCache()
    @ObservationIgnored private var projectedSongs: [Int64: LibrarySongItem] = [:]
    @ObservationIgnored private var subscribedArtistIDs: Set<Int64> = []
    @ObservationIgnored private var subscribedAlbumIDs: Set<Int64> = []
    @ObservationIgnored private var likedIDs: Set<Int64> = []
    @ObservationIgnored private var likedAt: [Int64: Date] = [:]
    @ObservationIgnored private var displayedOwner: Int64?
    @ObservationIgnored private var sessionRevision: UUID?
    @ObservationIgnored private var songsPublishGeneration = 0
    @ObservationIgnored private var songsPublishTask: Task<Void, Never>?
    @Observable final class DetailState {
        var artist: ArtistDetail?
        var album: CollectionDetail?
        var error: String?
    }
    private func state(_ route: String) -> DetailState {
        if let state = detailStates[route] { return state }
        let state = DetailState(); detailStates[route] = state; return state
    }
    var sessionIdentity: String { "\(store?.isReady == true):\(owner.map(String.init) ?? "guest"):\(store?.userID.map(String.init) ?? "guest")" }
    convenience init(account: NeteaseAccount, player: NowPlayingModel = AppContainer.shared.player,
                     playlistLibrary: PlaylistLibrary = AppContainer.shared.playlistLibrary) {
        self.init(account: account, container: .shared, player: player, playlistLibrary: playlistLibrary)
    }

    init(account: NeteaseAccount, container: AppContainer, player: NowPlayingModel? = nil,
         playlistLibrary: PlaylistLibrary? = nil) {
        self.account = account
        self.container = container
        self.player = player ?? container.player
        self.playlistLibrary = playlistLibrary ?? container.playlistLibrary
    }
    private var store: NeteaseArtistStore? { account.artists }
    private var owner: Int64? { account.isLoggingOut ? nil : account.sessionOwnerID }
    func connect() {
        guard !connected else { return }; connected = true
        store?.onContentChange = { [weak self] in self?.publish($0) }
        store?.onArtworkFailure = { [weak self] in self?.publishArtistArtworkFailure($0) }
        store?.onArtworkChange = { [weak self] urls in self?.scheduleArtworkPublish(urls) }
        container.catalog.openSongAlbum = { [weak self] song, open in self?.openSong(song, artist: nil, album: true, open: open) }
        container.catalog.openSongArtist = { [weak self] song, artist, open in self?.openSong(song, artist: artist, album: false, open: open) }
        container.catalog.cachedAlbumItem = { [weak self] key in
            guard let self, let store, store.userID == owner, store.sessionRevision == sessionRevision,
                  case .album(let id) = CatalogRouteIdentity(key),
                  let detail = detailStates["album:\(id)"]?.album else { return nil }
            return LibraryShelfItem(id: key, title: detail.title, subtitle: detail.subtitle, artwork: detail.artwork,
                                    sourceOwnerID: owner.map(String.init), albumBackdrop: detail.albumBackdrop)
        }
        container.catalog.actions = collectionActions
        container.catalog.activeArtistOwner = { [weak self] in
            guard let self, !account.isLoggingOut else { return nil }
            return owner.map(String.init)
        }
        container.catalog.activeArtistSession = { [weak self] in
            guard let self, let store, store.isReady, store.userID == owner, !account.isLoggingOut else { return nil }
            return store.sessionRevision
        }
        container.catalog.loadAlbumSongs = { [weak self] key in
            guard let self, let captured = self.owner, let store, store.userID == captured, !account.isLoggingOut
            else { throw NeteaseAccountError.authenticationRequired }
            let revision = store.sessionRevision
            let route = LibraryRoute.album(key)
            let available = await self.loadSongs(route)
            guard !Task.isCancelled, !account.isLoggingOut, captured == self.owner,
                  revision == store.sessionRevision else { throw CancellationError() }
            guard available, let id = Self.number(route), let detail = self.albumDetail(id) else { throw NeteaseAccountError.invalidResponse }
            return detail.songs
        }
        container.catalog.loadArtistDetail = { [weak self] key in
            guard let self, let captured = self.owner else { throw NeteaseAccountError.authenticationRequired }
            let route = LibraryRoute.artist(key)
            await self.load(route)
            guard captured == self.owner else { throw CancellationError() }
            guard let id = Self.number(route) else { return nil }
            if let detail = self.artistDetail(id) { return detail }
            if let error = self.error(route) {
                throw NSError(domain: "ArtistMusicIntegration", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
            }
            return nil
        }
        observe()
    }

    var libraryPortraits: LibraryArtistPortraitAccess {
        .init(snapshot: { [weak self] identity in
            guard let (store, id) = self?.portraitContext(identity) else { return nil }
            return .init(session: store.sessionRevision, knownURL: store.knownPortraitURL(id),
                         file: store.libraryPortraitFile(id))
        }, resolve: { [weak self] identity, revision in
            guard let (store, id) = self?.portraitContext(identity), revision == store.sessionRevision else { return }
            await store.prepareLibraryPortrait(id)
        })
    }

    func prepareCachedLibraryPortraits(_ identities: [LibraryArtistIdentity]) async {
        await withTaskGroup(of: Void.self) { group in
            for identity in identities {
                guard let (store, id) = portraitContext(identity) else { continue }
                let revision = store.sessionRevision
                group.addTask {
                    guard let file = await store.restoreCachedLibraryPortrait(id, session: revision) else { return }
                    _ = await LocalArtworkImages.load(file, pixels: 512)
                }
            }
        }
    }

    private func portraitContext(_ identity: LibraryArtistIdentity) -> (NeteaseArtistStore, Int64)? {
        guard let store, store.isReady, store.userID == owner, !account.isLoggingOut,
              identity.belongs(to: owner.map(String.init)), identity.onlineRoute != nil,
              let id = CatalogRouteIdentity.parseArtistID(identity.itemID) else { return nil }
        return (store, id)
    }
    private func observe() {
        withObservationTracking {
            _ = account.profile; _ = account.validationState; _ = account.hasRestored
            _ = account.music?.userID; _ = account.isLoggingOut
            _ = account.music?.likedIDs; _ = account.music?.likedAt
        } onChange: { [weak self] in Task { @MainActor in self?.observe() } }
        if sessionRevision != store?.sessionRevision || displayedOwner != owner { publish(.reset) }
        let music = owner == account.music?.userID && !account.isLoggingOut ? account.music : nil
        let newIDs = music?.likedIDs ?? []
        let newDates = music?.likedAt ?? [:]
        let changed = likedIDs.symmetricDifference(newIDs).union(Set(likedAt.keys).union(newDates.keys).filter { likedAt[$0] != newDates[$0] })
        likedIDs = newIDs; likedAt = newDates
        guard !changed.isEmpty else { return }
        var routes = Set<String>(), updated = false
        for id in changed {
            routes.formUnion(songRoutes[id] ?? [])
            if let value = songValues[id] { projectedSongs[id] = songItem(value); updated = true }
        }
        for route in routes { rebuild(route, updateSongs: false) }
        if updated { publishSongs() }
    }
    private func publish(_ change: NeteaseArtistStore.Change) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if sessionRevision != store?.sessionRevision || displayedOwner != owner {
                sessionRevision = store?.sessionRevision
                displayedOwner = owner
                songsPublishTask?.cancel()
                songsPublishTask = nil
                songsPublishGeneration &+= 1
                for task in backdropTasks.values { task.cancel() }
                backdropTasks = [:]; backdropSources = [:]; backdrops = [:]
                for state in detailStates.values { state.artist = nil; state.album = nil; state.error = nil }
                projectionCache.removeAll()
                artworkSongIDs = [:]; artworkRoutes = [:]; routeArtwork = [:]; routeSongs = [:]
                songRoutes = [:]; artistRoutes = [:]; albumRoutes = [:]; routeArtists = [:]; routeAlbums = [:]; songValues = [:]; projectedSongs = [:]; independentSongIDs = []
                retainedUnroutedSongIDs = []
                subscribedArtistIDs = []; subscribedAlbumIDs = []
            }
            guard let store, store.isReady, store.userID == owner else {
                if !container.catalog.artists.isEmpty { container.catalog.artists = [] }
                container.catalog.artistOwnerID = nil
                if !container.catalog.albums.isEmpty { container.catalog.albums = [] }
                container.songLibrary.replaceExternalSongs([], source: "artists"); return
            }
            switch change {
            case .reset:
                publishSubscribedArtists(); publishSubscribedAlbums()
                for id in store.details.keys { rebuild("artist:\(id)", updateSongs: true, publishSongs: false) }
                for id in store.albums.keys { rebuild("album:\(id)", updateSongs: true, publishSongs: false) }
                publishSongs(preferAsync: true)
            case .artist(let id): rebuild("artist:\(id)", updateSongs: true)
            case .album(let id): rebuild("album:\(id)", updateSongs: true)
            case .song(let id):
                if let value = store.cachedSong(id) { independentSongIDs.insert(id); updateSongs([value]); publishSongs() }
            case .subscribedArtists(let ids):
                publishSubscribedArtists(changedIDs: ids)
                let routes = ids.reduce(into: Set<String>()) { $0.formUnion(artistRoutes[$1] ?? []) }
                for route in routes { rebuild(route, updateSongs: false) }
            case .subscribedAlbums(let ids):
                publishSubscribedAlbums(changedIDs: ids)
                let routes = ids.reduce(into: Set<String>()) { $0.formUnion(albumRoutes[$1] ?? []) }
                for route in routes { rebuild(route, updateSongs: false) }
            case .error(let key):
                guard let id = key.split(separator: ":").last.flatMap({ Int64($0) }) else { return }
                let prefix = key.hasPrefix("album:") || key.hasPrefix("write:false:") ? "album" : "artist"
                rebuild("\(prefix):\(id)", updateSongs: false)
            }
        }
    }
    private func publishSubscribedArtists(changedIDs: Set<Int64>? = nil) {
        let values = store?.subscribedArtists ?? []
        subscribedArtistIDs = Set(values.map(\.id))
        let existing = Dictionary(container.catalog.artists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items = values.map { value in
            if changedIDs?.contains(value.id) == false, let item = existing["catalog:artist:\(value.id)"] { return item }
            return artistItem(value)
        }
        if container.catalog.artists != items { container.catalog.artists = items }
        container.catalog.artistOwnerID = owner.map(String.init)
    }
    private func publishSubscribedAlbums(changedIDs: Set<Int64>? = nil) {
        let values = store?.subscribedAlbums ?? []
        subscribedAlbumIDs = Set(values.map(\.id))
        let existing = Dictionary(container.catalog.albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items = values.map { value in
            if changedIDs?.contains(value.id) == false, let item = existing["catalog:album:\(value.id)"] { return item }
            return albumItem(value)
        }
        if container.catalog.albums != items { container.catalog.albums = items }
    }
    private func publishSongs(preferAsync: Bool = false) {
        if preferAsync, projectedSongs.count > 120 {
            songsPublishTask?.cancel()
            songsPublishGeneration &+= 1
            let generation = songsPublishGeneration
            let revision = sessionRevision
            let currentOwner = displayedOwner
            let keys = Array(projectedSongs.keys)
            songsPublishTask = Task { @MainActor [weak self] in
                let sortedKeys = await Task.detached(priority: .userInitiated) {
                    keys.sorted()
                }.value
                guard let self, !Task.isCancelled, self.songsPublishGeneration == generation,
                      self.sessionRevision == revision, self.displayedOwner == currentOwner else { return }
                self.songsPublishTask = nil
                let items = sortedKeys.compactMap { self.projectedSongs[$0] }
                container.songLibrary.replaceExternalSongs(items, source: "artists")
            }
            return
        }
        songsPublishTask?.cancel()
        songsPublishTask = nil
        songsPublishGeneration &+= 1
        container.songLibrary.replaceExternalSongs(projectedSongs.keys.sorted().compactMap { projectedSongs[$0] }, source: "artists")
    }
    @discardableResult private func discardUnreferencedSongs(removedFromRoute: Set<Int64> = []) -> Bool {
        let candidates = retainedUnroutedSongIDs.union(removedFromRoute)
        onInspectOrphanCandidates?(candidates.count)
        let orphanCandidates = candidates.filter {
            songRoutes[$0]?.isEmpty != false && !independentSongIDs.contains($0)
        }
        guard !orphanCandidates.isEmpty else {
            retainedUnroutedSongIDs = []
            return false
        }
        let referenced = Set(ReferencedLibrarySongs.collect(player: player, playlists: playlistLibrary)
            .filter { $0.onlineOwnerID == owner.map(String.init) }.compactMap(\.onlineSongID))
        retainedUnroutedSongIDs = orphanCandidates.intersection(referenced)
        let unused = orphanCandidates.subtracting(referenced)
        for id in unused {
            if let url = songValues[id]?.artworkURL { removeArtworkSong(id, from: url) }
            songValues[id] = nil; projectedSongs[id] = nil; songRoutes[id] = nil
            projectionCache.removeValue(forKey: id)
        }
        return !unused.isEmpty
    }
    @discardableResult private func updateSongs(_ values: [NeteaseMusicSong]) -> Bool {
        var changed = false
        for value in values {
            let item = songItem(value)
            if projectedSongs[value.id] != item { projectedSongs[value.id] = item; changed = true }
            let previousURL = songValues[value.id]?.artworkURL
            if previousURL != value.artworkURL {
                if let previousURL { removeArtworkSong(value.id, from: previousURL) }
                if let url = value.artworkURL { artworkSongIDs[url, default: []].insert(value.id) }
            }
            songValues[value.id] = value
        }
        return changed
    }
    private func removeArtworkSong(_ id: Int64, from url: URL) {
        artworkSongIDs[url]?.remove(id)
        if artworkSongIDs[url]?.isEmpty == true { artworkSongIDs[url] = nil }
    }
    private func rebuild(_ route: String, updateSongs shouldUpdateSongs: Bool, publishSongs shouldPublish: Bool = true) {
        guard let store, let id = route.split(separator: ":").last.flatMap({ Int64($0) }) else { return }
        let state = state(route)
        let values: [NeteaseMusicSong]
        var urls = Set<URL>(), artistIDs = Set<Int64>(), albumIDs = Set<Int64>()
        if route.hasPrefix("album:") {
            prepareBackdrop(id)
            state.album = makeAlbumDetail(id)
            state.error = store.errors["album:\(id)"]
            values = store.albums[id]?.songs ?? []
            if let url = store.albums[id]?.album.artworkURL { urls.insert(url) }
            albumIDs.insert(id)
        } else {
            state.artist = makeArtistDetail(id)
            state.error = store.errors["artist:\(id)"]
            values = store.details[id]?.songs ?? []
            if let url = store.details[id]?.artist.artworkURL { urls.insert(url) }
            artistIDs.insert(id)
            for value in store.releases[id] ?? [] {
                albumIDs.insert(value.id)
                if let url = value.artworkURL { urls.insert(url) }
            }
            for value in store.similar[id] ?? [] {
                artistIDs.insert(value.id)
                if let url = value.artworkURL { urls.insert(url) }
            }
        }
        if routeArtists[route] != artistIDs {
            for id in (routeArtists[route] ?? []).subtracting(artistIDs) { artistRoutes[id]?.remove(route) }
            for id in artistIDs { artistRoutes[id, default: []].insert(route) }
            routeArtists[route] = artistIDs
        }
        if routeAlbums[route] != albumIDs {
            for id in (routeAlbums[route] ?? []).subtracting(albumIDs) { albumRoutes[id]?.remove(route) }
            for id in albumIDs { albumRoutes[id, default: []].insert(route) }
            routeAlbums[route] = albumIDs
        }
        urls.formUnion(values.compactMap(\.artworkURL))
        if routeArtwork[route] != urls {
            for url in routeArtwork[route] ?? [] { artworkRoutes[url]?.remove(route) }
            for url in urls { artworkRoutes[url, default: []].insert(route) }
            routeArtwork[route] = urls
        }
        guard shouldUpdateSongs, routeSongs[route] != values else { return }
        let previousIDs = Set((routeSongs[route] ?? []).map(\.id))
        let currentIDs = Set(values.map(\.id))
        let removedIDs = previousIDs.subtracting(currentIDs)
        for id in removedIDs {
            songRoutes[id]?.remove(route)
        }
        for value in values { songRoutes[value.id, default: []].insert(route) }
        routeSongs[route] = values
        let changed = updateSongs(values)
        let removed = discardUnreferencedSongs(removedFromRoute: removedIDs)
        if shouldPublish && (changed || removed) { publishSongs() }
    }
    private func artwork(_ remote: URL?) -> Artwork {
        guard let remote, let store else { return .missing }
        if let file = store.cachedArtworkURL(remote) { return .file(file) }
        return .deferred(id: DeferredArtworkKey(domain: .artists, session: store.sessionRevision, url: remote).rawValue, placeholder: .missing)
    }
    func requestArtwork(for id: String) {
        guard let store, store.userID == owner,
              let url = DeferredArtworkRoute.remote(id, session: store.sessionRevision, domain: .artists) else { return }
        store.requestArtwork([url])
    }

    func cachedArtworkFile(for id: String) async -> URL? {
        guard let store else { return nil }
        let revision = store.sessionRevision, owner = store.userID
        return await DeferredArtworkRoute.cachedFile(id, session: revision, domain: .artists,
            isCurrent: { revision == store.sessionRevision && store.userID == owner && self.owner == owner }) { key in
                guard let url = key.remoteURL else { return nil }
                return await store.cachedArtworkFile(url)
            }
    }
    private func artistItem(_ value: NeteaseArtistReference) -> LibraryArtistItem {
        .init(id: CatalogRouteIdentity.artistID(value.id), name: value.name, artwork: artwork(value.artworkURL), isFavorite: subscribedArtistIDs.contains(value.id))
    }
    private func albumItem(_ value: NeteaseArtistAlbum) -> LibraryShelfItem {
        let cover = artwork(value.artworkURL)
        let prepared = LocalArtworkImages.cachedBackdrop(for: cover)
        let retained: AlbumArtworkBackdrop?
        if case .file(let url) = cover, backdropSources[value.id] == url { retained = backdrops[value.id] }
        else { retained = nil }
        let albumRouteID = CatalogRouteIdentity.albumID(value.id)
        let addedOrder = LibraryRecentAdditions.addedOrder(for: store?.albumAddedDate(value.id))
        return .init(id: albumRouteID, title: value.title, subtitle: value.artist, artwork: cover,
                     route: .album(albumRouteID), isFavorite: subscribedAlbumIDs.contains(value.id),
                     addedOrder: addedOrder, year: value.releaseYear, sourceOwnerID: owner.map(String.init),
                     albumArtist: value.artist, albumBackdrop: prepared ?? retained,
                     artistReferences: (value.artists ?? []).map {
                         .init(id: CatalogRouteIdentity.artistID($0.id), name: $0.name, artwork: artwork($0.artworkURL))
                     })
    }
    private func releaseItem(_ value: NeteaseArtistAlbum) -> LibraryShelfItem {
        var item = albumItem(value); item.subtitle = item.year.map { "\($0)年" }; return item
    }
    private func songItem(_ value: NeteaseMusicSong) -> LibrarySongItem {
        let url = value.artworkURL.flatMap { store?.cachedArtworkURL($0) }
        let owner = owner.map(String.init)
        let favorite = account.songFavorite(value.id, owner: self.owner) ?? .unliked
        return projectionCache.project(value, owner: owner, revision: store?.sessionRevision,
            isFavorite: favorite.isFavorite, favoriteAddedAt: favorite.addedAt, cachedArtworkURL: url) {
                OnlineSongProjector.makeSong(value,
                    id: OnlineSongIdentity.format(ownerID: owner, guestPrefix: "catalog-guest", song: value.id),
                    artwork: artwork(value.artworkURL), artworkURL: url, favorite: favorite)
            }
    }
    func artistDetail(_ id: Int64) -> ArtistDetail? { state("artist:\(id)").artist }
    private func makeArtistDetail(_ id: Int64) -> ArtistDetail? {
        guard store?.userID == owner, let value = store?.details[id] else { return nil }
        let releases = store?.releases[id] ?? []
        let singles = releases.filter { ["Single", "EP"].contains($0.type) }
        let albums = releases.filter { $0.type == "专辑" || $0.type == "Album" }
        var latest = releases.first.map(albumItem)
        if let first = releases.first { latest?.subtitle = "\(first.trackCount) 首歌曲" }
        var detail = ArtistDetail(name: value.artist.name, artwork: artwork(value.artist.artworkURL), isFavorite: subscribedArtistIDs.contains(id), albums: albums.map(releaseItem), id: "catalog:artist:\(id)", biography: value.biography, songs: value.songs.map(songItem), singles: singles.map(releaseItem), similar: (store?.similar[id] ?? []).map(artistItem), latest: latest, latestCaption: Self.albumReleaseDateText(releases.first?.publishTime), shareURL: value.artist.shareURL)
        for part in NeteaseArtistStore.ArtistDetailPart.allCases where owner != nil || part != .similar {
            let key = part.key(for: id)
            detail.errors[key] = store?.errors[key]
        }
        return detail
    }
    func albumDetail(_ id: Int64) -> CollectionDetail? {
        if let detail = state("album:\(id)").album { return detail }
        guard LibraryNetworkAccess.isOffline else { return nil }
        let tracks = container.songs.filter { $0.onlineAlbumID == id }.sorted(by: LibrarySongItem.albumOrder)
        guard let first = tracks.first else { return nil }
        return CollectionDetail(kind: .album, title: first.album, subtitle: first.albumArtist,
                                caption: CollectionDetail.releaseYearCaption(tracks.compactMap(\.year).first),
                                artwork: first.artwork, tint: Color(.systemBackground),
                                albumBackdrop: first.artworkBackdrop, songs: tracks, route: .album(first.albumID),
                                albumArtistRoute: container.albumArtistRoute(tracks: tracks))
    }
    private func makeAlbumDetail(_ id: Int64) -> CollectionDetail? {
        guard store?.userID == owner, let value = store?.albums[id] else { return nil }
        let item = albumItem(value.album)
        let cover: Artwork
        if case .file(let url) = item.artwork, LocalArtworkImages.cached(url, pixels: 0) == nil, backdropSources[id] != url {
            cover = .missing
        } else { cover = item.artwork }
        let artistRoute: LibraryRoute?
        if let artist = value.album.artists?.first, artist.id > 0,
           !artist.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            artistRoute = .artist(CatalogRouteIdentity.artistID(artist.id))
        } else {
            artistRoute = nil
        }
        return .init(kind: .album, title: value.album.title, subtitle: value.album.artist,
                     caption: CollectionDetail.releaseYearCaption(item.year), artwork: cover, tint: Color(.systemBackground),
                     albumBackdrop: item.albumBackdrop, isFavorite: item.isFavorite, songs: value.songs.map(songItem),
                     route: .album(item.id), albumReleaseDateText: Self.albumReleaseDateText(value.album.publishTime),
                     albumArtistRoute: artistRoute)
    }

    private static let gregorianCalendar = Calendar(identifier: .gregorian)

    static func albumReleaseDateText(_ date: Date?, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let date else { return nil }
        let format = Date.FormatStyle(locale: locale, calendar: Self.gregorianCalendar,
                                      timeZone: NeteaseArtistAlbum.releaseTimeZone).year().month().day()
        return date.formatted(format)
    }
    func destination(_ route: LibraryRoute) -> AnyView? {
        guard container.catalog.handles(route) else { return nil }
        return AnyView(ArtistCatalogDestination(route: route, integration: self))
    }
    func load(_ route: LibraryRoute) async {
        guard store?.userID == owner, let id = Self.number(route) else { return }
        switch route { case .album:
            await store?.loadAlbum(id: id)
            prepareBackdrop(id)
        default: await store?.loadArtist(id: id) }
    }
    func retryArtistDetail(_ route: LibraryRoute, key: String) async {
        guard let store, store.isReady, store.userID == owner, let id = Self.number(route),
              let part = NeteaseArtistStore.ArtistDetailPart.allCases.first(where: { $0.key(for: id) == key })
        else { return }
        await store.retryArtistDetail(part, id: id)
    }
    private func loadSongs(_ route: LibraryRoute) async -> Bool {
        guard let store, store.isReady, store.userID == owner, let id = Self.number(route) else { return false }
        if route.isCatalogAlbum { return await store.prepareAlbumPlayback(id: id) }
        return await store.prepareArtistPlayback(id: id)
    }
    private func publishArtistArtworkFailure(_ remote: URL) {
        guard let store, store.userID == owner, store.sessionRevision == sessionRevision else { return }
        let id = DeferredArtworkKey(domain: .artists, session: store.sessionRevision, url: remote).rawValue
        for route in artworkRoutes[remote] ?? [] {
            guard let detail = state(route).artist else { continue }
            if detail.artwork?.loadID == id { detail.$artwork.update(nil) }
            if let latest = detail.latest, latest.artwork.loadID == id { latest.$artwork.update(.missing) }
        }
    }

    private var artistArtworkBatcher = ArtworkUpdateBatcher()

    private func scheduleArtworkPublish(_ urls: Set<URL>) {
        guard let store, store.userID == owner, store.sessionRevision == sessionRevision else { return }
        let session = store.sessionRevision
        artistArtworkBatcher.enqueue(urls, session: session,
            isCurrent: { [weak self] in self?.store === store && self?.sessionRevision == session && store.sessionRevision == session },
            publish: { [weak self] in self?.publishArtwork($0) })
    }

    private func publishArtwork(_ urls: Set<URL>) {
        guard let store, store.userID == owner, store.sessionRevision == sessionRevision else { return }
        if discardUnreferencedSongs() { publishSongs() }
        var songs: [String: LibrarySongItem] = [:]
        var routes = Set<String>()
        for url in urls {
            routes.formUnion(artworkRoutes[url] ?? [])
            for id in artworkSongIDs[url] ?? [] {
                guard let value = songValues[id] else { continue }
                let item = songItem(value)
                songs[item.id] = item
                projectedSongs[id] = item
            }
        }
        for route in routes where route.hasPrefix("album:") {
            guard let id = Int64(route.dropFirst("album:".count)),
                  let remote = store.albums[id]?.album.artworkURL, urls.contains(remote),
                  store.cachedArtworkURL(remote) == nil else { continue }
            backdropTasks.removeValue(forKey: id)?.cancel()
            backdropSources[id] = nil
            backdrops[id] = nil
        }
        player.updateArtwork(songs)
        for route in routes {
            guard let id = route.split(separator: ":").last.flatMap({ Int64($0) }) else { continue }
            let current = state(route)
            if route.hasPrefix("album:"), let value = store.albums[id], let detail = current.album {
                let cover = artwork(value.album.artworkURL)
                if case .file(let url) = cover, LocalArtworkImages.cached(url, pixels: 0) == nil, backdropSources[id] != url {
                    detail.$artwork.update(.missing)
                } else { detail.$artwork.update(cover) }
                for song in detail.songs { if let image = songs[song.id] { song.publishArtwork(from: image) } }
            } else if let detail = current.artist {
                if let remote = store.details[id]?.artist.artworkURL, urls.contains(remote) { detail.$artwork.update(artwork(remote)) }
                let releases = Dictionary((store.releases[id] ?? []).map { ("catalog:album:\($0.id)", $0.artworkURL) }, uniquingKeysWith: { first, _ in first })
                for item in detail.albums + detail.singles + [detail.latest].compactMap({ $0 }) {
                    if let remote = releases[item.id] ?? nil, urls.contains(remote) { item.$artwork.update(artwork(remote)) }
                }
                let similar = Dictionary((store.similar[id] ?? []).map { ("catalog:artist:\($0.id)", $0.artworkURL) }, uniquingKeysWith: { first, _ in first })
                for item in detail.similar {
                    if let remote = similar[item.id] ?? nil, urls.contains(remote) { item.$artwork.update(artwork(remote)) }
                }
                for song in detail.songs { if let image = songs[song.id] { song.publishArtwork(from: image) } }
            }
        }
        let matchedArtists = store.subscribedArtists.filter { $0.artworkURL.map(urls.contains) == true }
        if !matchedArtists.isEmpty {
            let artistIndices = Dictionary(uniqueKeysWithValues: container.catalog.artists.enumerated().map { ($0.element.id, $0.offset) })
            for value in matchedArtists {
                if let index = artistIndices["catalog:artist:\(value.id)"] {
                    container.catalog.artists[index].$artwork.update(artwork(value.artworkURL))
                }
            }
        }
        let matchedAlbums = store.subscribedAlbums.filter { $0.artworkURL.map(urls.contains) == true }
        if !matchedAlbums.isEmpty {
            let albumIndices = Dictionary(uniqueKeysWithValues: container.catalog.albums.enumerated().map { ($0.element.id, $0.offset) })
            for value in matchedAlbums {
                if let index = albumIndices["catalog:album:\(value.id)"] {
                    container.catalog.albums[index].$artwork.update(artwork(value.artworkURL))
                }
            }
        }
        container.songLibrary.updateOnlineArtwork(songs, source: "artists")
        playlistLibrary.updateArtwork(songs: songs)
        for route in routes where route.hasPrefix("album:") {
            if let id = Int64(route.dropFirst("album:".count)) { prepareBackdrop(id) }
        }
    }

    private func prepareBackdrop(_ id: Int64) {
        guard let store, store.userID == owner, let remote = store.albums[id]?.album.artworkURL,
              let url = store.cachedArtworkURL(remote), backdropSources[id] != url, backdropTasks[id] == nil else { return }
        let revision = store.sessionRevision
        backdropTasks[id] = Task { [weak self] in
            _ = await LocalArtworkImages.load(url, pixels: 512)
            let backdrop = await LocalArtworkImages.loadBackdrop(for: url)
            guard let self, !Task.isCancelled, self.store?.sessionRevision == revision,
                  self.store?.userID == self.owner else { return }
            self.backdropTasks[id] = nil
            guard self.store?.albums[id]?.album.artworkURL == remote, self.store?.cachedArtworkURL(remote) == url else {
                self.prepareBackdrop(id)
                return
            }
            self.backdropSources[id] = url
            self.backdrops[id] = backdrop
            let state = self.state("album:\(id)")
            if var detail = state.album {
                detail.$artwork.update(.file(url))
                detail.albumBackdrop = self.backdrops[id]
                state.album = detail
            }
        }
    }

    func error(_ route: LibraryRoute) -> String? {
        guard let id = Self.number(route) else { return nil }
        return state((route.isCatalogAlbum ? "album:" : "artist:") + String(id)).error
    }
    static func number(_ route: LibraryRoute) -> Int64? {
        switch route {
        case .artist(let id), .artistSection(let id, _), .album(let id):
            CatalogRouteIdentity(id)?.itemID ?? Int64(id.split(separator: ":").last ?? "")
        default: nil
        }
    }
    func play(_ route: LibraryRoute, song: LibrarySongItem? = nil, shuffled: Bool = false, givesFeedback: Bool = true) {
        if owner == nil, let song {
            if let local = container.downloadedSong(for: song) {
                player.requestPlay([local], startingAt: 0, from: local.album, givesFeedback: givesFeedback)
            } else if LibraryNetworkAccess.allowOnlineAction() {
                showsLogin = true
            }
            return
        }
        guard owner != nil || LibraryNetworkAccess.isOffline else { showsLogin = true; return }
        let songs: [LibrarySongItem]
        let title: String
        guard let id = Self.number(route) else { return }
        if route.isCatalogAlbum { guard let detail = albumDetail(id) else { return }; songs = detail.songs; title = detail.title }
        else { guard let detail = artistDetail(id) else { return }; songs = detail.songs; title = detail.name }
        if let song, let index = songs.firstIndex(where: { $0.id == song.id }) { player.requestPlay(songs, startingAt: index, from: title, givesFeedback: givesFeedback) }
        else { player.requestPlay(songs, from: title, shuffled: shuffled, givesFeedback: givesFeedback) }
    }
    func toggle(_ route: LibraryRoute) {
        guard owner != nil else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return
        }
        guard let id = Self.number(route), let store else { return }
        let current = route.isCatalogAlbum
            ? store.subscribedAlbums.contains { $0.id == id }
            : store.subscribedArtists.contains { $0.id == id }
        setSubscribed(route, subscribed: !current)
    }

    @discardableResult func collectRelease(_ item: LibraryShelfItem) -> Task<Void, Never>? {
        guard let owner else {
            if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            return nil
        }
        guard item.sourceOwnerID == nil || item.sourceOwnerID == String(owner),
              let route = item.route else { return nil }
        return setSubscribed(route, subscribed: true)
    }

    @discardableResult func setSubscribed(_ route: LibraryRoute, subscribed: Bool) -> Task<Void, Never>? {
        guard LibraryNetworkAccess.allowOnlineAction() else { return nil }
        guard owner != nil else { showsLogin = true; return nil }
        guard let id = Self.number(route), let store, !account.isLoggingOut else { return nil }
        guard store.isReady, store.userID == owner else {
            container.toasts.show(.error("账户资料正在恢复，请稍后重试。"))
            return nil
        }
        let capturedOwner = owner
        let revision = store.sessionRevision
        let current = route.isCatalogAlbum
            ? store.subscribedAlbums.contains { $0.id == id }
            : store.subscribedArtists.contains { $0.id == id }
        guard current != subscribed else { return nil }
        LibraryHaptics.success()
        return Task {
            guard !Task.isCancelled, capturedOwner == owner, revision == store.sessionRevision,
                  !account.isLoggingOut else { return }
            do {
                try Task.checkCancellation()
                if route.isCatalogAlbum { try await store.setAlbumSubscribed(id: id, subscribed: subscribed) }
                else { try await store.setArtistSubscribed(id: id, subscribed: subscribed) }
                guard !Task.isCancelled, capturedOwner == owner, revision == store.sessionRevision else { return }
                let confirmed = route.isCatalogAlbum
                    ? store.subscribedAlbums.contains { $0.id == id }
                    : store.subscribedArtists.contains { $0.id == id }
                guard confirmed == subscribed else { throw NeteaseAccountError.invalidResponse }
                if !route.isCatalogAlbum { container.toasts.show(subscribed ? .favorited : .unfavorited) }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, capturedOwner == owner, revision == store.sessionRevision else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
    }
    func songActions(_ route: LibraryRoute) -> SongMenuActions {
        var actions = container.onlineSongActions(for: route, account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        actions.play = { [weak self] songs, index, _ in
            guard songs.indices.contains(index) else { return }
            self?.play(route, song: songs[index], givesFeedback: false)
        }
        if owner == nil {
            let login: (LibrarySongItem) -> Void = { [weak self] _ in self?.showsLogin = true }
            actions.addToPlaylist = login
            actions.isAsynchronousFavorite = { _ in true }
            actions.toggleFavorite = { if LibraryNetworkAccess.allowOnlineAction() { login($0) } }
            actions.removeFromFavorites = actions.toggleFavorite
        }
        return actions
    }
    var collectionActions: CollectionMenuActions {
        var actions = container.menuActions
        actions.defersQueueNotice = true
        actions.play = { [weak self] route, shuffle in
            guard let self else { return }
            if LibraryNetworkAccess.isOffline, let id = Self.number(route) {
                let selection = self.offlineCollection(route, id: id)
                guard !selection.songs.isEmpty else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
                self.player.requestPlay(selection.songs, from: selection.title, shuffled: shuffle)
                return
            }
            guard let captured = self.owner else { self.showsLogin = true; return }
            LibraryHaptics.impact()
            Task {
                let loaded = await self.loadSongs(route)
                guard !Task.isCancelled, captured == self.owner else { return }
                if loaded { self.play(route, shuffled: shuffle, givesFeedback: false) }
                else { self.container.toasts.show(.error(self.error(route) ?? "无法载入曲目")) }
            }
        }
        actions.toggleFavorite = { [weak self] in self?.toggle($0) }
        actions.playNext = { [weak self] route in self?.enqueue(route, next: true) }
        actions.playLater = { [weak self] route in self?.enqueue(route, next: false) }
        actions.addToPlaylist = { [weak self] route in self?.enqueue(route, next: nil) }
        return actions
    }
    private func offlineCollection(_ route: LibraryRoute, id: Int64) -> (songs: [LibrarySongItem], title: String) {
        let tracks: [LibrarySongItem]
        let title: String
        if route.isCatalogAlbum {
            let detail = albumDetail(id)
            tracks = detail?.songs ?? []
            title = detail?.title ?? "专辑"
        } else {
            let detail = artistDetail(id)
            tracks = detail?.songs ?? []
            title = detail?.name ?? "艺人"
        }
        let playable = tracks.compactMap { song -> LibrarySongItem? in
            if song.displaySource.isCatalogGuest { return container.downloadedSong(for: song) }
            return player.canPlayOffline(song) ? song : nil
        }
        if !playable.isEmpty { return (playable, title) }
        let artistID = CatalogRouteIdentity.artistID(id)
        let local = container.songs.filter { song in
            let matches = route.isCatalogAlbum ? song.onlineAlbumID == id : song.artistReferences.contains { $0.id == artistID }
            return matches && player.canPlayOffline(song)
        }
        return (local.sorted(by: LibrarySongItem.albumOrder), title)
    }

    private func enqueue(_ route: LibraryRoute, next: Bool?) {
        guard let id = Self.number(route) else { return }
        func apply(_ songs: [LibrarySongItem]) {
            if let next {
                if next { player.insertNext(songs) } else { player.appendLater(songs) }
                container.toasts.show(next ? .playingNext : .addedToQueue)
            } else {
                playlistLibrary.pendingAddition = .init(songs: songs)
            }
        }
        if LibraryNetworkAccess.isOffline {
            let selection = offlineCollection(route, id: id)
            guard !selection.songs.isEmpty else { _ = LibraryNetworkAccess.allowOnlineAction(); return }
            apply(selection.songs)
            return
        }
        guard let captured = owner else { showsLogin = true; return }
        let revision = store?.sessionRevision
        Task {
            let available = await loadSongs(route)
            guard !Task.isCancelled, captured == owner, revision == store?.sessionRevision, !account.isLoggingOut else { return }
            let songs = route.isCatalogAlbum ? albumDetail(id)?.songs : artistDetail(id)?.songs
            guard available, let songs, !songs.isEmpty else {
                container.toasts.show(.error(error(route) ?? "无法载入曲目"))
                return
            }
            apply(songs)
        }
    }
    private func openSong(_ song: LibrarySongItem, artist: String?, album: Bool, open: @escaping (LibraryRoute) -> Void) {
        let downloadedID = container.catalog.downloadedOnlineSongID?(song.id)
        guard song.onlineOwnerID == owner.map(String.init) || downloadedID != nil else { return }
        if album, let id = song.onlineAlbumID { open(.album("catalog:album:\(id)")); return }
        if !album, let ref = song.artistReferences.first(where: { artist == nil || $0.name == artist }) { open(.artist(ref.id)); return }
        guard let id = song.onlineSongID ?? downloadedID, let store else { return }
        let captured = owner
        let revision = store.sessionRevision
        Task {
            do {
                let value = try await store.song(id: id)
                guard captured == owner, revision == store.sessionRevision, !account.isLoggingOut else { return }
                if album {
                    if let albumID = value.albumID { open(.album("catalog:album:\(albumID)")) }
                } else if let ref = value.artists?.first(where: { artist == nil || $0.name == artist || artist == song.artist }) { open(.artist("catalog:artist:\(ref.id)")) }
            } catch is CancellationError { } catch { container.toasts.show(.error(error.localizedDescription)) }
        }
    }
}
private extension LibraryRoute {
    var isCatalogAlbum: Bool { if case .album = self { true } else { false } }
}
private struct ArtistCatalogDestination: View {
    let route: LibraryRoute
    let integration: ArtistMusicIntegration
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.libraryNavigationPreview) private var navigationPreview
    @State private var needsForegroundReload = false
    @State private var foregroundReloadTask: Task<Void, Never>?
    var body: some View {
        Group {
            if let id = ArtistMusicIntegration.number(route) {
                if case .album = route {
                    album(id)
                } else if let detail = integration.artistDetail(id) {
                    artistPage(detail)
                } else if let error = integration.error(route) {
                    ContentUnavailableView { Label("暂时无法读取", systemImage: "exclamationmark.circle") } description: { Text(error) } actions: {
                        Button("重试") {
                            Task { await integration.retryArtistDetail(route, key: NeteaseArtistStore.ArtistDetailPart.profile.key(for: id)) }
                        }
                    }
                } else if case .artist = route {
                    Color.black.ignoresSafeArea()
                } else { CatalogLoadingFeedback(title: "正在载入艺人") }
            }
        }.environment(\.songMenuActions, integration.songActions(route))
        .environment(\.collectionMenuActions, integration.collectionActions)
        .task(id: "\(route):\(integration.sessionIdentity)") { await integration.load(route) }
        .onChange(of: scenePhase) { _, new in
            if new == .background {
                needsForegroundReload = true
                foregroundReloadTask?.cancel()
                foregroundReloadTask = nil
            } else if new == .active, needsForegroundReload {
                needsForegroundReload = false
                foregroundReloadTask?.cancel()
                foregroundReloadTask = Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    guard !Task.isCancelled else { return }
                    await integration.load(route)
                }
            }
        }
        .onDisappear {
            foregroundReloadTask?.cancel()
            foregroundReloadTask = nil
        }
    }

    @ViewBuilder private func artistPage(_ detail: ArtistDetail) -> some View {
        let playSongRow: (LibrarySongItem) -> Void = { integration.play(route, song: $0, givesFeedback: false) }
        if case .artistSection(_, let section) = route {
            ArtistSectionView(detail: detail, section: section, playSong: playSongRow)
        } else {
            ArtistDetailView(detail: detail, playSong: { integration.play(route, song: $0) },
                             playSongRow: playSongRow, toggleFavorite: { integration.toggle(route) }, collectRelease: { item in
                integration.collectRelease(item)
            }, retry: { key in Task { await integration.retryArtistDetail(route, key: key) } })
        }
    }

    private func album(_ id: Int64) -> some View {
        let preview = navigationPreview.flatMap { $0.route == route ? $0 : nil }
        let loadedDetail = integration.albumDetail(id)
        let error = LibraryNetworkAccess.isOffline && loadedDetail != nil ? nil : integration.error(route)
        let detail = loadedDetail ?? preview.map {
            CollectionDetail(kind: .album, title: $0.title, subtitle: $0.subtitle, artwork: $0.artwork,
                             tint: .clear, albumBackdrop: $0.albumBackdrop, songs: [], route: route)
        }
        return CollectionDetailView(detail: detail, awaitingDetail: loadedDetail == nil && error == nil,
                                    loadError: error, retry: { Task { await integration.load(route) } })
    }
}

struct CatalogLoadingFeedback: View {
    let title: LocalizedStringKey
    @State private var showsProgress = false

    var body: some View {
        Group {
            if showsProgress {
                ProgressView(title)
                    .accessibilityIdentifier("catalog.loading")
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            showsProgress = false
            do {
                try await Task.sleep(for: .seconds(3))
                try Task.checkCancellation()
                showsProgress = true
            } catch {}
        }
        .onDisappear { showsProgress = false }
    }
}
