import SwiftUI
import Observation

@MainActor
protocol SearchIntegrationCoordinating: AnyObject {
    func searchDidRequestNavigationPreparation(_ preview: LibraryNavigationPreview)
    func searchDidPublishSongs()
}

@MainActor @Observable
final class SearchMusicIntegration {
    static let searchPrompt = "网易云音乐中的歌曲、艺人、专辑及歌单"
    let model = SearchPageModel(searchPrompt: SearchMusicIntegration.searchPrompt)
    var showsLogin = false
    @ObservationIgnored private let account: NeteaseAccount
    private let container: AppContainer
    @ObservationIgnored private let player: NowPlayingModel
    @ObservationIgnored private let playlistLibrary: PlaylistLibrary
    @ObservationIgnored private var connected = false
    @ObservationIgnored private var queryTask: Task<Void, Never>?
    @ObservationIgnored private var queryID = UUID()
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var sessionOwner: String?
    @ObservationIgnored private var resourceIndex = ArtworkReverseIndex<String, NeteaseSearchResource>()
    @ObservationIgnored private var artworkURLs: [String: URL] = [:]
    @ObservationIgnored private var artworkBatcher = ArtworkUpdateBatcher()
    @ObservationIgnored private var publishedSongs: [String: LibrarySongItem] = [:]
    @ObservationIgnored private var lastPublished: [String: LibrarySongItem] = [:]
    @ObservationIgnored private var displayedQuery = ""

    @ObservationIgnored private weak var coordinator: (any SearchIntegrationCoordinating)?
    @ObservationIgnored var onProjectGroup: ((Int) -> Void)?

    func setCoordinator(_ coordinator: (any SearchIntegrationCoordinating)?) {
        self.coordinator = coordinator
    }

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
    private var store: NeteaseSearchStore? { account.search }
    private var isCurrentSession: Bool {
        sessionID == store?.sessionID && store?.isChangingSession != true
    }

    func connect() {
        guard !connected else { return }; connected = true
        model.onQuery = { [weak self] in self?.runQuery() }
        model.onSubmit = { [weak self] in
            guard let self, isCurrentSession else { return }
            store?.record(model.query); runQuery()
        }
        model.onKind = { [weak self] in self?.runQuery() }
        model.onRetry = { [weak self] in Task { await self?.refresh() } }
        model.onRefresh = { [weak self] in await self?.refresh() }
        model.onMore = { [weak self] in Task { await self?.store?.loadMore() } }
        model.onCategory = { [weak self] name in
            guard let self, let store, isCurrentSession else { return }
            model.category = name; model.categoryItems = []; model.categoryLoading = true
            let revision = store.sessionScope.revision
            Task { [weak self] in
                guard let self, store.sessionScope.isCurrent(revision), self.isCurrentSession,
                      self.model.category == name else { return }
                await store.openCategory(name)
            }
        }
        model.onCategoryRefresh = { [weak self] in
            guard let self, let store, isCurrentSession, let name = model.category else { return }
            await store.openCategory(name, force: true)
        }
        model.onCategoryMore = { [weak self] in Task { await self?.store?.loadMoreCategory() } }
        model.onPrepareNavigation = { [weak self] in self?.coordinator?.searchDidRequestNavigationPreparation($0) }
        model.onOpen = { [weak self] in self?.play($0) }
        model.onRemoveHistory = { [weak self] query in
            guard let self else { return }
            store?.removeHistory(query); model.history = store?.recent() ?? []
        }
        store?.onArtworkChange = { [weak self] urls in self?.scheduleArtworkPublish(urls) }
        observeSearch()
        observeStatus()
        observeSongState()
    }

    private func observeSearch() {
        withObservationTracking {
            _ = store?.sessionID; _ = store?.isChangingSession
            _ = store?.request; _ = store?.page; _ = store?.suggestions
            _ = store?.categories; _ = store?.category; _ = store?.categoryPage
        } onChange: { [weak self] in Task { @MainActor in self?.observeSearch() } }
        if sessionID != store?.sessionID {
            let owner = store?.sessionOwnerID
            let changedOwner = sessionID != nil && sessionOwner != owner
            sessionID = store?.sessionID
            sessionOwner = owner
            queryTask?.cancel(); queryID = UUID()
            if changedOwner { clearSearchSelection() }
            resourceIndex.removeAll(); artworkURLs = [:]; publishedSongs = [:]
            artworkBatcher.cancel()
            lastPublished = [:]
            container.songLibrary.replaceExternalSongs([], source: "search")
            model.cachedGroups = [:]; model.groups = []; model.suggestions = []; model.categoryItems = []
            Task { await store?.loadCategories() }
            if !changedOwner {
                if let category = model.category { model.onCategory?(category) }
                if !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { runQuery() }
            }
        }
        publish()
    }

    private func observeStatus() {
        withObservationTracking {
            _ = store?.history; _ = store?.isLoading; _ = store?.isLoadingMore
            _ = store?.error; _ = store?.moreError; _ = store?.suggestionError
            _ = store?.isLoadingCategories; _ = store?.categoriesError
            _ = store?.isLoadingCategory; _ = store?.isLoadingMoreCategory
            _ = store?.categoryError; _ = store?.categoryMoreError
        } onChange: { [weak self] in Task { @MainActor in self?.observeStatus() } }
        if let store, isCurrentSession { publishStatus(store) }
    }

    private func clearSearchSelection() {
        displayedQuery = ""
        model.query = ""; model.kind = .combined
        model.submitted = false
        model.keywords = []
        model.error = nil; model.moreError = nil; model.hasMore = false
        model.isLoading = false; model.isLoadingMore = false
        model.category = nil
        model.categoryLoading = false; model.categoryMoreLoading = false; model.categoryHasMore = false
        model.categoryError = nil; model.categoryMoreError = nil
    }

    private func observeSongState() {
        withObservationTracking {
            _ = account.downloads?.records
            if let downloads = account.downloads, !downloads.availableFileIDs.isEmpty {
                _ = container.songLibrary.songs
            }
            _ = account.profile; _ = account.music?.userID; _ = account.isLoggingOut
            _ = account.music?.likedIDs; _ = account.music?.likedAt
        } onChange: { [weak self] in Task { @MainActor in self?.observeSongState() } }
        guard !resourceIndex.isEmpty || !publishedSongs.isEmpty || !model.groups.isEmpty
            || !model.suggestions.isEmpty || !model.categoryItems.isEmpty else { return }
        publish()
    }

    @discardableResult
    private func runQuery(force: Bool = false) -> Task<Void, Never>? {
        guard let store, isCurrentSession else { return nil }
        queryTask?.cancel()
        let id = UUID(); queryID = id
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = model.kind, submitted = model.submitted
        if displayedQuery != query {
            displayedQuery = query
            model.cachedGroups = [:]; model.groups = []
            if !publishedSongs.isEmpty || !resourceIndex.isEmpty {
                let referenced = ReferencedLibrarySongs.collect(player: player, playlists: playlistLibrary)
                let categorySongs = model.categoryItems.compactMap(\.song)
                let categoryResourceIDs = Set(model.categoryItems.map(\.id))
                let ids = Set(referenced.map(\.id)).union(categorySongs.map(\.id))
                let owner = store.sessionOwnerID
                let onlineIDs = Set((referenced + categorySongs).compactMap { item -> Int64? in
                    if let owner {
                        return item.onlineOwnerID == owner ? item.onlineSongID : nil
                    }
                    return DownloadMusicIntegration.guestDownloadSongID(item.id)
                })
                publishedSongs = publishedSongs.filter { ids.contains($0.key) }
                resourceIndex.filter { rid, res in
                    categoryResourceIDs.contains(rid) || res.song.map { onlineIDs.contains($0.id) } == true
                }
                let liveResourceIDs = Set(resourceIndex.keys)
                artworkURLs = artworkURLs.filter { DeferredArtworkKey(rawValue: $0.key).map { liveResourceIDs.contains($0.payload) } == true }
            }
        }
        model.history = store.history
        model.error = nil; model.moreError = nil; model.hasMore = false
        if !submitted { model.keywords = []; model.suggestions = [] }
        model.isLoading = !query.isEmpty
        let revision = store.sessionScope.revision
        let task = Task {
            defer {
                if Task.isCancelled, store.sessionScope.revision == revision, queryID == id, isCurrentSession {
                    publishStatus(store)
                    model.isLoading = false
                }
            }
            guard store.sessionScope.isCurrent(revision), queryID == id, isCurrentSession else { return }
            await store.cancelQuery()
            guard store.sessionScope.isCurrent(revision), queryID == id, isCurrentSession else { return }
            guard !query.isEmpty else { model.isLoading = false; publish(); return }
            if submitted {
                await store.search(query, kind: NeteaseSearchKind(rawValue: kind.rawValue) ?? .combined, force: force)
            } else {
                await store.suggest(query)
            }
            guard store.sessionScope.isCurrent(revision), queryID == id, isCurrentSession else { return }
            model.isLoading = false; publish()
        }
        queryTask = task
        return task
    }

    private func refresh() async {
        if !model.isSearching && !model.submitted {
            await store?.loadCategories(force: true)
        } else {
            guard !Task.isCancelled, let task = runQuery(force: true) else { return }
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
    }

    private func publish() {
        guard let store, isCurrentSession else { return }
        assign(\.ownerID, store.sessionOwnerID)
        assign(\.categories, Self.categoryItems(store.categories))
        if model.submitted {
            let groups = matchesCurrentRequest(store) ? (store.page?.groups.map(mapGroup) ?? []) : []
            assign(\.groups, groups)
            if model.cachedGroups[model.kind] != groups { model.cachedGroups[model.kind] = groups }
        } else if model.isSearching {
            assign(\.keywords, store.suggestions.keywords)
            assign(\.suggestions, store.suggestions.resources.map(mapItem))
        }
        if store.category == model.category {
            assign(\.categoryItems, store.categoryPage?.groups.flatMap(\.items).map(mapItem) ?? [])
        }
        publishStatus(store)
        publishSongs()
    }

    private func matchesCurrentRequest(_ store: NeteaseSearchStore) -> Bool {
        let query = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !query.isEmpty && store.request?.query == query && store.request?.kind.rawValue == model.kind.rawValue
    }

    private func publishStatus(_ store: NeteaseSearchStore) {
        assign(\.history, store.history)
        if model.submitted {
            let matches = matchesCurrentRequest(store)
            if matches { assign(\.isLoading, store.isLoading) }
            assign(\.error, matches ? store.error : nil)
            assign(\.moreError, matches ? store.moreError : nil)
            assign(\.hasMore, matches && store.page?.hasMore == true && model.kind != .combined)
            assign(\.isLoadingMore, store.isLoadingMore)
        } else if model.isSearching {
            assign(\.error, store.suggestionError)
        } else {
            assign(\.isLoading, store.isLoadingCategories)
            assign(\.error, store.categoriesError)
        }
        if store.category == model.category {
            assign(\.categoryLoading, store.isLoadingCategory)
            assign(\.categoryMoreLoading, store.isLoadingMoreCategory)
            assign(\.categoryHasMore, store.categoryPage?.hasMore == true)
            assign(\.categoryError, store.categoryError)
            assign(\.categoryMoreError, store.categoryMoreError)
        }
    }

    static func categoryItems(_ categories: [NeteaseSearchCategory]) -> [MusicSearchCategory] {
        categories.enumerated().map { index, item in
            .init(id: item.id, title: item.name, colorIndex: index, group: item.group, isHot: item.isHot)
        }
    }

    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<SearchPageModel, Value>, _ value: Value) {
        if model[keyPath: keyPath] != value { model[keyPath: keyPath] = value }
    }

    private func mapGroup(_ group: NeteaseSearchGroup) -> MusicSearchGroup {
        onProjectGroup?(group.items.count)
        return .init(kind: MusicSearchKind(rawValue: group.kind.rawValue) ?? .song, items: group.items.map(mapItem), hasMore: group.hasMore)
    }
    private func mapItem(_ resource: NeteaseSearchResource) -> MusicSearchItem {
        mapItem(resource, retainingPreviousArtwork: true)
    }
    private func mapItem(_ resource: NeteaseSearchResource, retainingPreviousArtwork: Bool) -> MusicSearchItem {
        resourceIndex.upsert(resource, id: resource.id, url: resource.artworkURL)
        let kind = MusicSearchKind(rawValue: resource.kind.rawValue) ?? .song
        var cover = artwork(resource.artworkURL, id: resource.id, placeholder: resource.kind == .playlist ? .playlist : .missing)
        if retainingPreviousArtwork, case .deferred = cover,
           let existingCover = existingDisplayedArtwork(forResourceID: resource.id),
           case .file = existingCover {
            cover = existingCover
        }
        var song: LibrarySongItem?
        if let value = resource.song {
            let favorite = account.songFavorite(value.id, owner: store?.sessionOwnerID.flatMap(Int64.init)) ?? .unliked
            if let downloads = account.downloads, downloads.availableFileIDs.contains(value.id),
               let record = downloads.records[value.id],
               let local = container.songLibrary.song(id: record.relativePath) {
                song = favorite.applying(to: local)
            } else {
                let id = OnlineSongIdentity.format(ownerID: store?.sessionOwnerID, guestPrefix: "search-guest", song: value.id)
                let coverFileURL: URL? = if case .file(let url) = cover { url } else { nil }
                let resolvedArtworkURL = value.artworkURL.flatMap { store?.cachedArtwork($0) } ?? coverFileURL
                var projected = OnlineSongProjector.makeSong(
                    value,
                    id: id,
                    artwork: cover,
                    artworkURL: resolvedArtworkURL,
                    favorite: favorite
                )
                if retainingPreviousArtwork {
                    projected = projected.retainingArtwork(from: publishedSongs[id] ?? container.songLibrary.song(id: id))
                }
                song = projected
            }
            if let song, publishedSongs[song.id] != song { publishedSongs[song.id] = song }
        }
        let route: LibraryRoute?
        switch resource.kind {
        case .album: route = .album(CatalogRouteIdentity.albumID(resource.resourceID))
        case .artist: route = .artist(CatalogRouteIdentity.artistID(resource.resourceID))
        case .playlist: route = .playlist(PlaylistRouteIdentity.homePlaylistID(resource.resourceID))
        default: route = nil
        }
        let playlistCategory = resource.kind == .playlist ? account.home?.officialPlaylistCategory(id: resource.resourceID) : nil
        let radarCover = resource.kind == .playlist
            ? RadarPlaylistTheme.match(title: resource.title, creator: resource.subtitle, category: playlistCategory)
                .map(RadarPlaylistArtworkStore.cardArtwork(for:))
            : nil
        let title = resource.kind == .playlist
            ? NeteasePlaylistTitle.display(resource.title, creator: resource.subtitle, category: playlistCategory)
            : resource.title
        let subtitle = resource.kind == .playlist
            ? NeteaseBrandText.display(resource.subtitle)
            : resource.subtitle
        return .init(id: resource.id, kind: kind, title: title, subtitle: subtitle,
                     artwork: radarCover ?? song?.artwork ?? cover, song: song, route: route)
    }

    private func existingDisplayedArtwork(forResourceID id: String) -> Artwork? {
        if let item = model.categoryItems.first(where: { $0.id == id }) { return item.artwork }
        if let item = model.suggestions.first(where: { $0.id == id }) { return item.artwork }
        for group in model.groups {
            if let item = group.items.first(where: { $0.id == id }) { return item.artwork }
        }
        return nil
    }

    private func artwork(_ remote: URL?, id: String, placeholder: ArtworkPlaceholder = .missing) -> Artwork {
        guard let remote else { return placeholder == .playlist ? .playlist : .missing }
        let key = DeferredArtworkKey(domain: .search, session: sessionID?.uuidString ?? "guest", payload: id).rawValue
        artworkURLs[key] = remote
        if let file = store?.cachedArtwork(remote) { return .file(file) }
        return .deferred(id: key, placeholder: placeholder)
    }
    func requestArtwork(for id: String) {
        guard let store, let sessionID, sessionID == store.sessionID,
              DeferredArtworkRoute.key(id, session: sessionID, domain: .search) != nil,
              let url = artworkURLs[id] else { return }
        store.requestArtwork(url)
    }
    func cachedArtworkFile(for id: String) async -> URL? {
        await resolveArtworkFile(for: id, cachedOnly: true)
    }

    func resolveArtworkFile(for id: String, cachedOnly: Bool = false) async -> URL? {
        guard let store, let sessionID else { return nil }
        return await DeferredArtworkRoute.cachedFile(id, session: sessionID, domain: .search,
            isCurrent: { sessionID == store.sessionID }) { key in
                guard let url = artworkURLs[key.rawValue] else { return nil }
                return await store.resolveArtworkFile(url, cachedOnly: cachedOnly)
            }
    }

    private func scheduleArtworkPublish(_ urls: Set<URL>) {
        guard let store, isCurrentSession, let session = sessionID else { return }
        artworkBatcher.enqueue(urls, session: session,
            isCurrent: { [weak self] in self?.store === store && self?.sessionID == session && self?.isCurrentSession == true },
            publish: { [weak self] in self?.publishArtwork($0) })
    }

    private func publishArtwork(_ urls: Set<URL>) {
        guard isCurrentSession else { return }
        let affected = resourceIndex.values(matching: urls)
        guard !affected.isEmpty else { return }
        let replacements = Dictionary(affected.map { ($0.id, mapItem($0, retainingPreviousArtwork: false)) },
                                      uniquingKeysWith: { _, latest in latest })
        let songs = Dictionary(replacements.values.compactMap(\.song).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        player.updateArtwork(songs)
        func update(_ items: [MusicSearchItem]) {
            for item in items {
                guard let replacement = replacements[item.id] else { continue }
                item.$artwork.update(replacement.artwork)
                if let song = replacement.song { item.song?.publishArtwork(from: song) }
            }
        }
        update(model.suggestions); update(model.categoryItems)
        for group in model.groups { update(group.items) }
        for groups in model.cachedGroups.values {
            for group in groups { update(group.items) }
        }
        container.songLibrary.updateOnlineArtwork(songs, source: "search")
        playlistLibrary.updateArtwork(songs: songs)
    }

    private func publishSongs() {
        guard publishedSongs != lastPublished else { return }
        lastPublished = publishedSongs
        let values = publishedSongs.values.sorted { $0.id < $1.id }
        container.songLibrary.replaceExternalSongs(values, source: "search")
        coordinator?.searchDidPublishSongs()
    }

    func play(_ item: MusicSearchItem) {
        guard isCurrentSession, let target = item.song else { return }
        let isCategorySelection = model.category != nil
            && model.categoryItems.contains(where: { $0.id == item.id || $0.song?.id == target.id })
        let primaryCandidates: [MusicSearchItem]
        let sourceTitle: String
        if isCategorySelection {
            primaryCandidates = model.categoryItems
            sourceTitle = model.category ?? model.query
        } else if model.submitted {
            primaryCandidates = model.groups.flatMap(\.items)
            sourceTitle = model.query
        } else if !model.suggestions.isEmpty {
            primaryCandidates = model.suggestions
            sourceTitle = model.query
        } else if !model.categoryItems.isEmpty {
            primaryCandidates = model.categoryItems
            sourceTitle = model.category ?? model.query
        } else {
            primaryCandidates = [item]
            sourceTitle = model.query
        }
        let candidates = primaryCandidates.contains(where: { $0.song?.id == target.id }) ? primaryCandidates : [item]
        let songs = candidates.compactMap(\.song).filter { candidate in
            candidate.id == target.id || !requiresLogin(for: candidate)
        }
        guard let index = songs.firstIndex(where: { $0.id == target.id }) else { return }
        if requiresLogin(for: target), !player.canPlayOffline(target) {
            guard LibraryNetworkAccess.allowOnlineAction() else { return }
            showsLogin = true
            return
        }
        let sourceOwnerID = sessionOwner ?? (store == nil ? nil : NowPlayingModel.guestSourceOwnerID)
        player.requestPlay(songs, startingAt: index, from: sourceTitle, sourceOwnerID: sourceOwnerID, givesFeedback: false)
    }

    private func requiresLogin(for song: LibrarySongItem) -> Bool {
        if DownloadMusicIntegration.guestDownloadSongID(song.id) != nil { return true }
        guard let owner = song.onlineOwnerID else { return false }
        return account.restoredPlaybackIdentity != .signedIn(owner)
    }

    var songActions: SongMenuActions {
        var actions = container.onlineSongActions(for: .category(.songs), account: account, player: player) { [weak self] in
            self?.showsLogin = true
        }
        let favorite = actions.toggleFavorite, add = actions.addToPlaylist
        func authorized(_ song: LibrarySongItem, _ action: (LibrarySongItem) -> Void) {
            if requiresLogin(for: song) {
                if LibraryNetworkAccess.allowOnlineAction() { showsLogin = true }
            } else { action(song) }
        }
        actions.play = { [weak self] songs, index, source in
            guard let self, songs.indices.contains(index) else { return }
            let target = songs[index]
            if self.requiresLogin(for: target), !self.player.canPlayOffline(target) {
                if LibraryNetworkAccess.allowOnlineAction() { self.showsLogin = true }
                return
            }
            let playable = songs.filter {
                $0.id == target.id || !self.requiresLogin(for: $0) || self.player.canPlayOffline($0)
            }
            guard let resolvedIndex = playable.firstIndex(where: { $0.id == target.id }) else { return }
            let sourceOwnerID = self.sessionOwner ?? (self.store == nil ? nil : NowPlayingModel.guestSourceOwnerID)
            self.player.requestPlay(playable, startingAt: resolvedIndex, from: source, sourceOwnerID: sourceOwnerID, givesFeedback: false)
        }
        actions.playAfterPreparation = actions.play
        let removeFavorite = actions.removeFromFavorites
        actions.toggleFavorite = { authorized($0, favorite) }
        actions.removeFromFavorites = { authorized($0, removeFavorite) }
        actions.addToPlaylist = { authorized($0, add) }
        return actions
    }
}
