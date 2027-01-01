import FrontAMCore
import FrontAMPages
import Observation
import SwiftUI

@MainActor struct HomeFeedPlaylistCovers {
    let session: UUID?
    private var index = ArtworkReverseIndex<Int64, [ArtworkResourceState<Artwork>]>()

    init(session: UUID?) { self.session = session }

    mutating func register(_ card: ArtworkResourceState<Artwork>, playlist: Int64, remote: URL?) {
        var cards = index[playlist] ?? []
        cards.append(card)
        index.upsert(cards, id: playlist, url: remote)
    }

    mutating func update(playlist: Int64, remote: URL?, session: UUID, onlyIfMissing: Bool = false, cover: @autoclosure () -> Artwork) {
        guard self.session == session, let targets = index[playlist] else { return }
        if onlyIfMissing, index.url(for: playlist) != nil { return }
        index.setURL(remote, for: playlist)
        let replacement = cover()
        for card in targets { card.update(replacement) }
    }

    func publish(filesFor urls: Set<URL>, session: UUID, artwork: (URL) -> Artwork) {
        guard self.session == session else { return }
        for url in urls {
            let playlists = index.ids(for: url)
            guard !playlists.isEmpty else { continue }
            let cover = artwork(url)
            for playlist in playlists {
                for card in index[playlist] ?? [] { card.update(cover) }
            }
        }
    }
}

@MainActor
protocol HomeWidgetContentObserving: AnyObject {
    func homeContentDidChangeForWidget()
}

@MainActor
private struct HomeSimilarSongPlayer: SimilarSongPlaying {
    weak var home: HomeMusicIntegration?

    func playSimilarSongs(for song: LibrarySongItem) {
        home?.playSimilarSongs(for: song)
    }

    func supportsSimilarSongs(for song: LibrarySongItem) -> Bool {
        home?.onlineSongIDForSimilar(song) != nil
    }
}

@MainActor
private struct HomeDetailPlaylistService: PlaylistOnlineServing {
    weak var home: HomeMusicIntegration?

    var showsOfflineTracks: Bool { false }
    var supportsRetry: Bool { false }
    func localTrack(for songID: String) -> LibrarySongItem? { nil }
    func completeAccountOrder(for playlistID: String) -> [String]? { nil }

    func loadOnlinePlaylist(id: String) async {
        guard let home else { return }
        do {
            let retry = home.detailLibrary.onlineErrors[id] != nil
            try await home.load(id, loadMore: retry && home.detailLibrary.onlineHasMore.contains(id), force: retry)
        } catch {}
    }

    func loadMoreOnlinePlaylist(id: String) async {
        do { try await home?.load(id, loadMore: true) } catch {}
    }

    func completeOnlinePlaylist(id: String) async -> Bool {
        guard let home else { return false }
        do { try await home.load(id, complete: true); return true } catch { return false }
    }

    func retryOnline() async {}

    func unsubscribeOnlinePlaylist(id: String) {
        home?.changeCollection(id, subscribed: false)
    }
}

@MainActor
private struct HomePlaybackContinuationService: PlaybackContinuationProviding {
    weak var home: HomeMusicIntegration?

    var canRequestHeartRecommendations: Bool {
        home?.account.home?.canRequestHeartRecommendations == true
    }

    var isRecommendationsOffline: Bool { LibraryNetworkAccess.isOffline }
    var supportsRecommendations: Bool { home != nil }

    func recommendationOwner(for song: LibrarySongItem) -> String? {
        home?.recommendationOwner(for: song)
    }

    func fetchRecommendations(for request: AutoplayRequest) async throws -> [LibrarySongItem] {
        guard let home else { throw CancellationError() }
        return try await home.fetchRecommendations(for: request)
    }

    func didQueueRecommendations() {
        home?.publish()
    }

    func recommendationsUnavailable() {
        home?.container.toasts.show(.error("暂时无法获取自动连播推荐，请重试"))
    }

    func replenishQueue(continuation: PlaybackQueueContinuation, shouldAdvance: Bool, playbackEnded: Bool) {
        home?.replenishRoaming(continuation: continuation, shouldAdvance: shouldAdvance, playbackEnded: playbackEnded)
    }
}

@MainActor @Observable final class HomeMusicIntegration {
    static let featuredCards: [(action: HomeQuickAction, subtitle: String)] = [
        (.dailySongs, ""),
        (.heartMode, "播放心动推荐"),
        (.hotSongs, ""),
        (.privateRoaming, "开始漫游播放")
    ]

    enum PendingHomeAction {
        case collection(Pending)
        case feedPlayback(FeedPlaybackSelection)
        case quickAction(HomeQuickAction)
        case similarSeed(songID: Int64, title: String)
        case similarArtists(cardID: String, artistIDs: [Int64], stationTitle: String)
        case similarSongs(cardID: String, songIDs: [Int64], stationTitle: String)
    }

    struct Pending {
        enum Selection {
            case collection(shuffled: Bool)
            case rows(songIDs: [Int64], selectedIndex: Int)
        }

        let route: String
        let pageID: UUID?
        let selection: Selection
    }

    struct FeedPlaybackSelection {
        let songs: [NeteaseMusicSong]
        let index: Int
        let title: String
        let givesFeedback: Bool
    }

    struct LoadedCollection {
        var item: LibraryPlaylistItem
        let songs: [NeteaseMusicSong]
        private let orderedArtwork: OrderedArtworkURLIndex<NeteaseMusicSong>

        init(item: LibraryPlaylistItem, songs: [NeteaseMusicSong]) {
            self.item = item
            self.songs = songs
            self.orderedArtwork = OrderedArtworkURLIndex(songs, url: \.artworkURL)
        }

        func forEachSong(matching urls: Set<URL>, _ visit: (NeteaseMusicSong) -> Void) {
            orderedArtwork.forEachMatching(urls, url: \.artworkURL, visit)
        }
    }

    struct HeroStationSession {
        let key: String
        let sourceTitle: String
        let continuation: PlaybackQueueContinuation?
        var songs: [LibrarySongItem]
        var currentIndex: Int
    }

    private struct PlaybackArtworkDemand: Hashable {
        let entry: UUID
        let identity: String
        let isCurrent: Bool
    }

    private struct QueueArtworkBindings {
        let revision: UInt64
        var byRemoteURL: [URL: [Int]]
        var byFileURL: [URL: [Int]]
        var byOnlineSongID: [Int64: [Int]]
    }

    private struct CatalogVersion: Equatable {
        let session: UUID?
        let revision: UInt64?
    }

    let model = HomeContentModel()
    let heroDeckModel = HomeHeroDeckModel()
    let ribbonPaletteState = HomeRibbonPaletteState()
    let detailLibrary = PlaylistLibrary(playlists: [], folders: [])
    var showsLogin = false
    var openNowPlaying: () -> Void = {}
    @ObservationIgnored private weak var widgetContentObserver: (any HomeWidgetContentObserving)?
    @ObservationIgnored var onMediaSuggestionsContentChanged: (@MainActor () -> Void)?
    private(set) var cachedSongs: [LibrarySongItem] = []

    func setWidgetContentObserver(_ observer: (any HomeWidgetContentObserving)?) {
        widgetContentObserver = observer
    }

    var cachedDailySongsForWidget: [LibrarySongItem] {
        guard let userID = effectiveOwnerID, let home = account.home, home.userID == userID else { return [] }
        return home.currentDailySongs.filter { !$0.unavailable }.map(mapSong)
    }

    let account: NeteaseAccount
    let container: AppContainer
    let player: NowPlayingModel
    private var connected = false
    var activeRoute: String?
    var activePageID: UUID?
    @ObservationIgnored private var pendingPlaybackToken: NowPlayingModel.PlaybackToken?
    var pendingAction: PendingHomeAction? {
        didSet { pendingPlaybackToken = pendingAction == nil ? nil : player.playbackToken }
    }
    var playbackTask: Task<Void, Never>?
    var playbackRevision = UUID()
    struct PreservedEntryArtwork {
        let artwork: Artwork
        let remoteURL: URL?
    }

    var loaded: [String: LoadedCollection] = [:]
    @ObservationIgnored var preservesOriginalArtworkRouteIDs: Set<String> = []
    @ObservationIgnored var preservedEntryArtwork: [String: PreservedEntryArtwork] = [:]

    func preservedRemoteURL(for artwork: Artwork) -> URL? {
        switch artwork {
        case .file(let fileURL):
            return knownFileToRemote[fileURL.standardizedFileURL]
        case .deferred(let deferredID, _):
            return DeferredArtworkKey(rawValue: deferredID)?.remoteURL
        default:
            return nil
        }
    }

    var pending: Pending? {
        if case .collection(let request) = pendingAction { return request }
        return nil
    }

    var pendingQuickAction: HomeQuickAction? {
        if case .quickAction(let action) = pendingAction { return action }
        return nil
    }

    @ObservationIgnored private var favoriteOwner: String?
    @ObservationIgnored private var publishedLikedIDs: Set<Int64> = []
    @ObservationIgnored private var publishedLikedAt: [Int64: Date] = [:]
    var owner: String?
    @ObservationIgnored private var autoplayAvailable = false
    var effectiveOwnerID: Int64? { account.isLoggingOut ? nil : account.sessionOwnerID }
    var authenticatedOwnerID: Int64? {
        guard !showsLogin, !account.isAuthenticating, account.validationState == .valid,
              let userID = effectiveOwnerID, owner == String(userID),
              account.home?.userID == userID, account.home?.isReady == true,
              account.music?.userID == userID else { return nil }
        return userID
    }
    @ObservationIgnored private var queueArtworkBindings: QueueArtworkBindings?
    @ObservationIgnored private var playbackArtworkDemands: Set<PlaybackArtworkDemand> = []
    @ObservationIgnored private var playbackArtworkTasks: [PlaybackArtworkDemand: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var knownSessionRevisions: Set<String> = []
    @ObservationIgnored private var knownRemoteToFile: [URL: URL] = [:]
    @ObservationIgnored private var knownFileToRemote: [URL: URL] = [:]
    @ObservationIgnored private var artworkSongIndex = ArtworkReverseIndex<Int64, NeteaseMusicSong>()
    @ObservationIgnored var feedPlaylistCovers = HomeFeedPlaylistCovers(session: nil)
    @ObservationIgnored var feedArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
    @ObservationIgnored var heroPlaylistCovers = HomeFeedPlaylistCovers(session: nil)
    @ObservationIgnored var heroArtwork: [URL: [ArtworkResourceState<Artwork>]] = [:]
    @ObservationIgnored private var retainedArtworkIDs: Set<String> = []
    @ObservationIgnored var ribbonPaletteTasks: [HomeQuickAction: (session: UUID, remote: URL, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var retainedArtworkSession: UUID?
    @ObservationIgnored private var cachedSongsPublishTask: Task<Void, Never>?
    @ObservationIgnored private var cachedSongsGeneration = 0
    @ObservationIgnored private var projectedCatalog: CatalogVersion?
    @ObservationIgnored private var projectedLikedIDs: Set<Int64> = []
    @ObservationIgnored private var projectedLikedAt: [Int64: Date] = [:]
    @ObservationIgnored private var cachedSongIndices: [String: Int] = [:]
    @ObservationIgnored private var hasConnectedPublish = false
    @ObservationIgnored private var pendingGuestRefreshAfterLogout = false
    @ObservationIgnored private var scheduledPublishTask: Task<Void, Never>?
    @ObservationIgnored private let projectionCache = OnlineSongProjectionCache()
    private let artworkBatcher = ArtworkUpdateBatcher()
    @ObservationIgnored var roamingFill: Task<Void, Never>?
    @ObservationIgnored var roamingGeneration = UUID()
    @ObservationIgnored var roamingAdvance = false
    @ObservationIgnored var roamingPlaybackEnded = false
    @ObservationIgnored var activeHeroStation: (key: String, queueGeneration: UInt64)?
    @ObservationIgnored var heroStationSessions: [String: HeroStationSession] = [:]

    convenience init(account: NeteaseAccount, player: NowPlayingModel = AppContainer.shared.player) {
        self.init(account: account, container: .shared, player: player)
    }

    init(account: NeteaseAccount, container: AppContainer, player: NowPlayingModel? = nil) {
        self.account = account
        self.container = container
        self.player = player ?? container.player
    }

    func makeSimilarSongPlayer() -> any SimilarSongPlaying {
        HomeSimilarSongPlayer(home: self)
    }

    func makeDetailPlaylistService() -> any PlaylistOnlineServing {
        HomeDetailPlaylistService(home: self)
    }

    func makePlaybackContinuationProvider() -> any PlaybackContinuationProviding {
        HomePlaybackContinuationService(home: self)
    }

    func recommendationOwner(for song: LibrarySongItem) -> String? {
        guard let home = account.home, let user = effectiveOwnerID,
              self.owner == String(user), !account.isLoggingOut, home.userID == user, home.canRequestAutoplay,
              self.resolvedOnlineSongID(song, owner: String(user)) != nil else { return nil }
        return String(user)
    }

    func fetchRecommendations(for request: AutoplayRequest) async throws -> [LibrarySongItem] {
        guard let home = account.home, let owner = recommendationOwner(for: request.current),
              let seed = resolvedOnlineSongID(request.current, owner: owner) else { throw CancellationError() }
        let revision = home.sessionRevision
        let end = request.replacing ? player.autoplayReplacementIndex : player.occurrences.count
        let excluded = Set(player.occurrences.prefix(end).compactMap { resolvedOnlineSongID($0.song, owner: owner) })
        let songs: [NeteaseMusicSong]
        do {
            switch request.mode {
            case .heart:
                songs = try await home.heartRecommendations(seedID: seed)
            case .personalFM:
                songs = try await home.nextRoamingSongs()
            case .similarSongs, .similarArtists:
                let seedSongIDs = request.seeds.compactMap { resolvedOnlineSongID($0, owner: owner) }
                if request.mode == .similarArtists {
                    var artistIDs = request.seeds.flatMap {
                        $0.artistReferences.compactMap { CatalogRouteIdentity.parseArtistID($0.id) }
                    }.filter { $0 > 0 }
                    if artistIDs.isEmpty, !seedSongIDs.isEmpty {
                        var cachedByID: [Int64: NeteaseMusicSong] = [:]
                        for song in home.cachedSongs { cachedByID[song.id] = song }
                        if let music = account.music {
                            for detail in music.details.values {
                                for song in detail.songs where cachedByID[song.id] == nil {
                                    cachedByID[song.id] = song
                                }
                            }
                        }
                        artistIDs = seedSongIDs.flatMap { cachedByID[$0]?.artists?.map(\.id) ?? [] }.filter { $0 > 0 }
                        if artistIDs.isEmpty, let credential = home.credential {
                            let fetched = (try? await home.client.songs(ids: Array(seedSongIDs.prefix(3)), credential: credential)) ?? []
                            artistIDs = fetched.flatMap { $0.artists?.map(\.id) ?? [] }.filter { $0 > 0 }
                        }
                    }
                    if !artistIDs.isEmpty {
                        songs = try await home.autoplaySimilarSongs(sourceType: .artist, sourceIDs: artistIDs, excluding: excluded)
                    } else {
                        songs = try await home.autoplaySimilarSongs(sourceType: .song, sourceIDs: seedSongIDs, excluding: excluded)
                    }
                } else {
                    songs = try await home.autoplaySimilarSongs(sourceType: .song, sourceIDs: seedSongIDs, excluding: excluded)
                }
            }
        } catch NeteaseAccountError.network(let code) {
            throw URLError(code)
        } catch NeteaseAccountError.http(let status) where (500...599).contains(status) {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        guard account.home === home, revision == home.sessionRevision, recommendationOwner(for: request.current) == owner else {
            throw CancellationError()
        }
        let fresh = songs.filter { !excluded.contains($0.id) && !$0.unavailable }
        if !fresh.isEmpty { retainReferencedSongs(adding: fresh) }
        return fresh.map(mapSong)
    }

    /// Connects Home UI models, `detailLibrary`, and NeteaseHomeStore observation without mutating
    /// shared `AppContainer` or `NowPlayingModel` service slots (bound atomically by `AppRuntime`).
    func connectStore() {
        guard !connected else { return }
        connected = true
        model.login = { [weak self] in self?.showsLogin = true }
        model.refresh = { [weak self] in
            guard let self, let home = self.account.home, home.userID == self.effectiveOwnerID else { return }
            self.model.isLoading = true
            defer {
                let currentHome = self.account.home
                let matches = currentHome?.userID == self.effectiveOwnerID
                self.model.isLoading = matches && (currentHome?.refreshingSources.contains(.feed) == true)
            }
            let shouldRevalidate = self.account.validationState == .unverified && self.effectiveOwnerID != nil
            async let revalidation: Void = shouldRevalidate ? self.account.revalidate(refreshHome: false) : ()
            await home.refresh()
            await revalidation
        }
        model.retryIssue = { [weak self] id in
            guard let self, let source = NeteaseHomeStore.RetrySource(rawValue: id),
                  let home = self.account.home, home.userID == self.effectiveOwnerID else { return }
            await home.retry(source)
        }
        model.play = { [weak self] section, item in self?.playFeed(section: section, item: item) }
        model.performQuickAction = { [weak self] action in self?.requestQuickAction(action) }
        model.prepareNavigation = { [weak self] in self?.prepareNavigation($0) }
        heroDeckModel.playSimilarSeed = { [weak self] seedID, seedTitle in
            self?.requestSimilarHeroPlayback(seedSongID: seedID, seedTitle: seedTitle)
        }
        heroDeckModel.playSimilarArtists = { [weak self] cardID, artistIDs, stationTitle in
            self?.requestSimilarArtistsPlayback(cardID: cardID, artistIDs: artistIDs, stationTitle: stationTitle)
        }
        heroDeckModel.playSimilarSongs = { [weak self] cardID, songIDs, stationTitle in
            self?.requestSimilarSongsPlayback(cardID: cardID, songIDs: songIDs, stationTitle: stationTitle)
        }
        account.home?.onChange = { [weak self] in self?.schedulePublish() }
        account.home?.onDetailChange = { [weak self] in self?.publishDetail($0) }
        account.home?.onArtworkChange = { [weak self] in self?.scheduleArtworkPublish($0) }
        detailLibrary.configureOnlineService(makeDetailPlaylistService())
        heroDeckModel.songMenuActions = homeFeedSongActions()
        observe()
        observeCurrentSong()
        observePlaybackArtwork()
        observeRecent()
    }

    /// Standalone connection helper (primarily for isolated tests without `AppRuntime`).
    func connect() {
        connectStore()
        player.configureContinuation(makePlaybackContinuationProvider())
        if player.reportingObserver == nil {
            player.configureReporting(AppPlaybackReportingCoordinator(playlistLibrary: container.playlistLibrary, onlineLibrary: nil))
        }
    }

    private func collectPlaybackArtworkDemands() -> Set<PlaybackArtworkDemand> {
        guard !account.isLoggingOut, let userID = effectiveOwnerID,
              let home = account.home, home.canRequestQueueArtwork,
              home.userID == userID, player.hasCurrent else { return [] }
        _ = home.sessionRevision
        _ = player.queueRevision
        knownSessionRevisions.insert(home.sessionRevision.uuidString)
        let ownerID = String(userID)
        let current = player.currentIndex
        let indices = [current] + [player.nextPlaybackIndex].compactMap { $0 }
        var seen = Set<String>()
        return Set(indices.compactMap { index in
            guard player.occurrences.indices.contains(index) else { return nil }
            let entry = player.occurrences[index]
            let song = entry.song
            guard song.onlineOwnerID == ownerID || song.onlineOwnerID == nil,
                  let identity = song.artwork.loadID,
                  DeferredArtworkKey(rawValue: identity)?.domain == .home,
                  seen.insert(identity).inserted else { return nil }
            return PlaybackArtworkDemand(entry: entry.id, identity: identity, isCurrent: index == current)
        })
    }

    private func syncPlaybackArtworkDemands(_ demands: Set<PlaybackArtworkDemand>) {
        for demand in playbackArtworkDemands.subtracting(demands) {
            let flipped = PlaybackArtworkDemand(entry: demand.entry, identity: demand.identity, isCurrent: !demand.isCurrent)
            if !demands.contains(flipped) {
                playbackArtworkTasks.removeValue(forKey: demand)?.task.cancel()
            }
            playbackArtworkDemands.remove(demand)
        }
        for demand in demands.subtracting(playbackArtworkDemands) {
            let previous = PlaybackArtworkDemand(entry: demand.entry, identity: demand.identity, isCurrent: !demand.isCurrent)
            let pending = playbackArtworkTasks.removeValue(forKey: previous)?.task
            playbackArtworkDemands.remove(previous)
            startPlaybackArtworkTask(for: demand, after: pending)
        }
    }

    private func startPlaybackArtworkTask(for demand: PlaybackArtworkDemand, after pending: Task<Void, Never>?) {
        guard let underlying = requestQueueArtwork(for: demand.identity, foreground: true, after: pending) else {
            playbackArtworkDemands.remove(demand)
            return
        }
        playbackArtworkDemands.insert(demand)
        let token = UUID()
        let wrapper = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                await underlying.value
            } onCancel: {
                underlying.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            if self.playbackArtworkTasks[demand]?.id == token {
                self.playbackArtworkTasks.removeValue(forKey: demand)
                self.playbackArtworkDemands.remove(demand)
            }
        }
        playbackArtworkTasks[demand] = (token, wrapper)
    }

    private func observePlaybackArtwork() {
        let demands: Set<PlaybackArtworkDemand> = withObservationTracking {
            collectPlaybackArtworkDemands()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePlaybackArtwork() }
        }
        syncPlaybackArtworkDemands(demands)
    }

    func retryPlaybackArtworkIfNeeded() {
        syncPlaybackArtworkDemands(collectPlaybackArtworkDemands())
    }

    private func observe() {
        withObservationTracking {
            _ = account.home?.userID
            _ = account.isLoggingOut
            _ = account.isAuthenticating
            _ = account.validationState
            _ = account.music?.userID
            _ = account.music?.isOffline
            _ = account.music?.likedIDs
            _ = account.music?.likedAt
            _ = account.music?.playlists
            _ = account.music?.likedSongRevision
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        schedulePublish()
        syncCollectedPlaylists()
        refreshOpenCollectionFavorites()
    }

    private func refreshOpenCollectionFavorites() {
        guard owner != nil, account.music?.userID.map(String.init) == owner else { return }
        let liked = account.music?.likedIDs ?? []
        let times = account.music?.likedAt ?? [:]
        let changed = publishedLikedIDs.symmetricDifference(liked).union(
            Set(publishedLikedAt.keys).union(times.keys).filter { publishedLikedAt[$0] != times[$0] })
        let ownerChanged = favoriteOwner != owner
        favoriteOwner = owner; publishedLikedIDs = liked; publishedLikedAt = times
        for (id, value) in loaded where ownerChanged || value.songs.contains(where: { changed.contains($0.id) }) {
            updateDetail(id, item: value.item, songs: value.songs)
        }
    }

    private func observeCurrentSong() {
        withObservationTracking {
            _ = player.current
            _ = player.currentIndex
            _ = player.queueRevision
            _ = player.queueGeneration
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeCurrentSong() }
        }
        syncActiveHeroStationProgress()
        if retainReferencedSongs() {
            publish()
        } else {
            publishQuickActions()
        }
    }

    @discardableResult
    func retainReferencedSongs(adding songs: [NeteaseMusicSong] = []) -> Bool {
        guard let home = account.home, let owner, home.userID.map(String.init) == owner,
              effectiveOwnerID == home.userID else { return false }
        let references = ReferencedLibrarySongs.collect(player: player, playlists: container.playlistLibrary)
        let ids = Set(references.filter { $0.onlineOwnerID == owner }.compactMap(\.onlineSongID))
        return home.retainReferencedSongs(ids: ids.union(songs.map(\.id)), adding: songs)
    }

    private func observeRecent() {
        withObservationTracking {
            _ = container.playlistLibrary.playlists
            _ = container.songLibrary.songs
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecent() }
        }
        if retainReferencedSongs() { publish() }
        refreshRetainedArtwork()
        syncOpenCollectionStates()
    }

    static func playlistArtwork(id: Int64, home: NeteaseHomeStore?) -> Artwork {
        guard let home else { return .playlist }
        if let detail = home.cachedDetail(id: id),
           let remote = detail.displayArtworkURL(ownerID: home.userID),
           let file = home.cachedArtworkURL(remote: remote) { return .file(file) }
        return .deferred(id: DeferredArtworkKey(domain: .homePlaylist, session: home.sessionRevision, playlistID: id).rawValue, placeholder: .playlist)
    }

    private func recordKnownArtworkFile(remote: URL, file: URL) {
        let standardized = file.standardizedFileURL
        knownRemoteToFile[remote] = standardized
        knownFileToRemote[standardized] = remote
    }

    private func isSameOwnerHomeArtworkKey(_ id: String, home: NeteaseHomeStore) -> Bool {
        guard let key = DeferredArtworkKey(rawValue: id), key.domain == .home else { return false }
        if key.session == home.sessionRevision.uuidString { return true }
        if knownSessionRevisions.contains(key.session) { return true }
        guard let owner, home.userID.map(String.init) == owner else { return false }
        return player.occurrences.contains {
            ($0.song.onlineOwnerID == owner || $0.song.onlineOwnerID == nil) && $0.song.artwork.loadID == id
        }
    }

    func refreshedHeroStationSongs(_ songs: [LibrarySongItem], home: NeteaseHomeStore?) -> [LibrarySongItem] {
        guard let home else { return songs }
        knownSessionRevisions.insert(home.sessionRevision.uuidString)
        let manager = FileManager.default
        return songs.map { song in
            if let loadID = song.artwork.loadID,
               let key = DeferredArtworkKey(rawValue: loadID),
               key.domain == .home,
               let remote = key.remoteURL {
                var updated = song
                if let file = home.cachedArtworkURL(remote: remote) {
                    recordKnownArtworkFile(remote: remote, file: file)
                    updated.artwork = .file(file)
                    updated.artworkURL = file
                } else if key.session != home.sessionRevision.uuidString {
                    updated.artwork = .deferred(
                        id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue,
                        placeholder: .missing
                    )
                    updated.artworkURL = nil
                }
                return updated
            }
            let fileURL: URL?
            if let existing = song.artworkURL { fileURL = existing }
            else if case .file(let existing) = song.artwork { fileURL = existing }
            else { fileURL = nil }
            if let fileURL, fileURL.isFileURL, !manager.fileExists(atPath: fileURL.path) {
                let standardized = fileURL.standardizedFileURL
                let remote = knownFileToRemote[standardized]
                    ?? song.onlineSongID.flatMap { artworkSongIndex[$0]?.artworkURL }
                var updated = song
                if let remote {
                    updated.artwork = artwork(remote, placeholder: .missing)
                    updated.artworkURL = home.cachedArtworkURL(remote: remote)
                } else {
                    updated.artwork = .missing
                    updated.artworkURL = nil
                }
                return updated
            }
            return song
        }
    }

    @discardableResult
    func handleMissingQueueArtworkFile(_ url: URL) -> Bool {
        guard let home = account.home, home.userID == effectiveOwnerID else { return false }
        let standardized = url.standardizedFileURL
        var replacements: [String: LibrarySongItem] = [:]
        for entry in player.occurrences {
            let queued = entry.song
            guard queued.onlineOwnerID == owner || queued.onlineOwnerID == nil else { continue }
            let fileURL: URL?
            if let existing = queued.artworkURL { fileURL = existing }
            else if case .file(let existing) = queued.artwork { fileURL = existing }
            else { fileURL = nil }
            guard fileURL?.standardizedFileURL == standardized else { continue }
            let remote = knownFileToRemote[standardized]
                ?? queued.onlineSongID.flatMap { artworkSongIndex[$0]?.artworkURL }
            guard let remote else { continue }
            var updated = queued
            updated.artwork = .deferred(
                id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue,
                placeholder: .missing
            )
            updated.artworkURL = nil
            replacements[queued.id] = updated
        }
        guard !replacements.isEmpty else { return false }
        if let remote = knownFileToRemote.removeValue(forKey: standardized) {
            knownRemoteToFile.removeValue(forKey: remote)
        }
        player.updateArtwork(replacements)
        queueArtworkBindings = nil
        retryPlaybackArtworkIfNeeded()
        return true
    }

    func artwork(_ remote: URL?, placeholder: ArtworkPlaceholder = .playlist,
                 cachedCovers: [URL: URL]? = nil) -> Artwork {
        guard let remote, let home = account.home else { return placeholder == .playlist ? .playlist : .missing }
        knownSessionRevisions.insert(home.sessionRevision.uuidString)
        if let file = cachedCovers?[remote] ?? home.cachedArtworkURL(remote: remote) {
            recordKnownArtworkFile(remote: remote, file: file)
            return .file(file)
        }
        return .deferred(id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue, placeholder: placeholder)
    }

    func requestArtwork(for id: String) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let allowStale = isSameOwnerHomeArtworkKey(id, home: home)
        guard let url = DeferredArtworkRoute.remote(id, session: home.sessionRevision, domain: .home, allowStaleSession: allowStale) else { return }
        home.requestArtwork([url])
    }

    func requestQueueArtwork(for id: String, foreground: Bool,
                             after pending: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard !account.isLoggingOut, let home = account.home,
              let userID = home.userID, userID == account.sessionOwnerID else { pending?.cancel(); return nil }
        let allowStale = isSameOwnerHomeArtworkKey(id, home: home)
        guard let url = DeferredArtworkRoute.remote(id, session: home.sessionRevision, domain: .home, allowStaleSession: allowStale) else { pending?.cancel(); return nil }
        return home.requestQueueArtwork(url, foreground: foreground, after: pending)
    }

    func resolveArtworkFile(for id: String, cachedOnly: Bool = false) async -> URL? {
        guard let home = account.home else { return nil }
        let revision = home.sessionRevision, owner = home.userID
        let allowStale = isSameOwnerHomeArtworkKey(id, home: home)
        return await DeferredArtworkRoute.cachedFile(id, session: revision, allowStaleSession: allowStale,
            isCurrent: { revision == home.sessionRevision && home.userID == owner && effectiveOwnerID == owner }) { key in
                switch key.domain {
                case .home:
                    guard let remote = key.remoteURL else { return nil }
                    return await home.resolveArtworkFile(remote, cachedOnly: cachedOnly)
                case .homePlaylist:
                    guard let number = key.playlistID else { return nil }
                    if cachedOnly {
                        let isChart = home.isChartPlaylist(id: number)
                        guard let detail = try? await home.restoreCachedDetail(id: number, publish: false),
                              let remote = detail.displayArtworkURL(ownerID: owner, isChart: isChart) else { return nil }
                        return await home.cachedArtworkFile(remote)
                    }
                    return try? await home.playlistArtworkFile(id: number)
                default:
                    return nil
                }
            }
    }

    func schedulePublish() {
        let currentOwner = effectiveOwnerID.map(String.init)
        guard hasConnectedPublish, owner == currentOwner, pendingAction == nil else {
            publish()
            return
        }
        guard scheduledPublishTask == nil else { return }
        scheduledPublishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled else { return }
            self.scheduledPublishTask = nil
            self.publish()
        }
    }

    func publish() {
        scheduledPublishTask?.cancel()
        scheduledPublishTask = nil
        let currentOwner = effectiveOwnerID.map(String.init)
        if account.isLoggingOut {
            pendingGuestRefreshAfterLogout = true
        }
        if owner != currentOwner {
            if player.continuation?.ownerID != currentOwner { player.stopAutomaticContinuation() }
            roamingGeneration = UUID()
            roamingFill?.cancel()
            roamingFill = nil
            roamingAdvance = false
            roamingPlaybackEnded = false
            activeHeroStation = nil
            heroStationSessions = [:]
            if owner != nil {
                cancelPendingNavigationActions()
                if currentOwner == nil && (account.isLoggingOut || account.validationState == .signedOut) {
                    pendingGuestRefreshAfterLogout = true
                }
            }
            if currentOwner != nil {
                pendingGuestRefreshAfterLogout = false
            }
            model.quickActionRoute = nil
            model.quickActionPreview = nil
            model.isLoading = false
            queueArtworkBindings = nil
            for (_, entry) in playbackArtworkTasks { entry.task.cancel() }
            playbackArtworkTasks.removeAll()
            playbackArtworkDemands.removeAll()
            knownSessionRevisions.removeAll()
            knownRemoteToFile.removeAll()
            knownFileToRemote.removeAll()
            owner = currentOwner
            for id in detailLibrary.playlists.map(\.id) where id.hasPrefix("home:") {
                var item = LibraryPlaylistItem(id: id, title: "播放列表", artwork: .playlist, sourceOwnerID: currentOwner)
                item.isReadOnlyContent = true
                detailLibrary.setExternalCollection(item: item, songs: [])
                detailLibrary.setPlaylistDetailReceived(false, for: id)
                detailLibrary.setOnlineHasMore(id, false)
            }
            loaded = [:]
            preservesOriginalArtworkRouteIDs.removeAll()
            preservedEntryArtwork.removeAll()
            cachedSongs = []
            cachedSongIndices.removeAll()
            container.songLibrary.replaceExternalSongs([])
            artworkSongIndex.removeAll()
            projectionCache.removeAll()
            projectedCatalog = nil
            artworkBatcher.cancel()
            cachedSongsPublishTask?.cancel()
            cachedSongsPublishTask = nil
            cachedSongsGeneration &+= 1
            if currentOwner == nil {
                cancelPendingPlayback()
                if account.validationState == .requiresLogin, let home = account.home, home.userID == nil {
                    let revision = home.sessionRevision
                    Task { [weak self] in
                        guard let self, self.effectiveOwnerID == nil, home.sessionRevision == revision else { return }
                        await home.refresh(force: false)
                    }
                }
            }
        }
        if currentOwner == nil, !account.isLoggingOut, pendingGuestRefreshAfterLogout,
           account.validationState == .signedOut, let home = account.home, home.userID == nil {
            pendingGuestRefreshAfterLogout = false
            if home.feed == nil {
                let revision = home.sessionRevision
                Task { [weak self] in
                    guard let self, self.effectiveOwnerID == nil, !self.account.isLoggingOut,
                          home.sessionRevision == revision else { return }
                    await home.refresh(force: false)
                }
            }
        }
        if model.navigationOwnerID != currentOwner { model.navigationOwnerID = currentOwner }
        updateLikedSongs()
        if player.isAutomaticContinuationEnabled {
            let lostPlaylist = account.home?.userID == account.music?.userID
                && account.home?.userID != nil && account.home?.canRequestHeartRecommendations == false
            let mode = (player.pendingRecommendation ?? player.continuation)?.autoplayMode ?? .heart
            if account.isLoggingOut || (mode == .heart && lostPlaylist) { player.stopAutomaticContinuation() }
        }
        let available = !player.isRecommendationsOffline && currentOwner != nil && account.home?.canRequestAutoplay == true
            && (player.autoplayMode != .heart || account.home?.canRequestHeartRecommendations == true)
        if available != autoplayAvailable {
            autoplayAvailable = available
            player.autoplayAvailabilityChanged()
        }
        publishFeed()
        resumePendingActions()
        if model.isGuest != (currentOwner == nil) { model.isGuest = currentOwner == nil }
        for (id, value) in loaded { updateDetail(id, item: value.item, songs: value.songs) }
        retainReferencedSongs()
        let values = account.home?.userID == effectiveOwnerID ? account.home?.cachedSongs ?? [] : []
        let allowAsync = hasConnectedPublish && account.home?.userID != nil
        hasConnectedPublish = true
        syncCachedSongs(values, home: account.home?.userID == effectiveOwnerID ? account.home : nil, preferAsync: allowAsync)
        refreshRetainedArtwork(contentChanged: true)
        widgetContentObserver?.homeContentDidChangeForWidget()
        onMediaSuggestionsContentChanged?()
    }

    func triggerRevalidationForPendingActionIfNeeded() {
        guard effectiveOwnerID != nil, account.validationState == .unverified else { return }
        let expectedOwner = effectiveOwnerID
        Task { @MainActor [weak self] in
            guard let self, self.effectiveOwnerID == expectedOwner,
                  self.account.validationState == .unverified else { return }
            await self.account.revalidate(refreshHome: false)
            guard !Task.isCancelled else { return }
            if self.authenticatedOwnerID != nil {
                self.resumePendingActions()
            } else if self.account.validationState == .requiresLogin || self.effectiveOwnerID == nil {
                self.showsLogin = true
            } else if self.pendingAction != nil,
                      self.account.validationState == .unverified,
                      !self.showsLogin {
                self.pendingAction = nil
                let message = (self.account.error?.isEmpty == false)
                    ? self.account.error!
                    : "网络连接异常，暂时无法验证账号状态"
                self.container.toasts.show(.error(message))
            }
        }
    }

    func resumePendingActions() {
        if let pendingPlaybackToken, pendingPlaybackToken != player.playbackToken {
            pendingAction = nil
            return
        }
        switch pendingAction {
        case .collection:
            resumePendingPlayback()
        case .quickAction(let action):
            guard authenticatedOwnerID != nil else { return }
            pendingAction = nil
            guard allowsQuickAction(action) else { return }
            runQuickAction(action)
        case .similarSeed(let songID, let title):
            guard authenticatedOwnerID != nil else { return }
            pendingAction = nil
            if LibraryNetworkAccess.allowOnlineAction() {
                runSimilarHeroPlayback(seedSongID: songID, seedTitle: title)
            }
        case .similarArtists(let cardID, let artistIDs, let stationTitle):
            guard authenticatedOwnerID != nil else { return }
            pendingAction = nil
            if LibraryNetworkAccess.allowOnlineAction() {
                runSimilarArtistsPlayback(cardID: cardID, artistIDs: artistIDs, stationTitle: stationTitle)
            }
        case .similarSongs(let cardID, let songIDs, let stationTitle):
            guard authenticatedOwnerID != nil else { return }
            pendingAction = nil
            if LibraryNetworkAccess.allowOnlineAction() {
                runSimilarSongsPlayback(cardID: cardID, songIDs: songIDs, stationTitle: stationTitle)
            }
        case .feedPlayback(let selection):
            guard let userID = authenticatedOwnerID else { return }
            pendingAction = nil
            player.requestPlay(
                selection.songs.map(mapSong),
                startingAt: selection.index,
                from: selection.title,
                sourceOwnerID: String(userID),
                givesFeedback: selection.givesFeedback
            )
        case nil:
            break
        }
    }

    private func publishDetail(_ number: Int64) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init),
              let detail = home.cachedDetail(id: number) else { return }
        let isChart = home.isChartPlaylist(id: number, playlist: detail.playlist)
        let resolvedRemote = home.resolvedPlaylistArtworkURL(id: number, detail: detail)
        feedPlaylistCovers.update(playlist: number, remote: resolvedRemote,
                                  session: home.sessionRevision, onlyIfMissing: !isChart,
                                  cover: artwork(resolvedRemote))
        heroPlaylistCovers.update(playlist: number, remote: resolvedRemote,
                                  session: home.sessionRevision, onlyIfMissing: !isChart,
                                  cover: artwork(resolvedRemote))
        let route = "home:playlist:\(number)"
        let hasOpenDetail = detailLibrary.playlist(route) != nil
        if hasOpenDetail { applyDetail(detail, id: route, clearError: detail.hasInitialPage) }
        if number == home.hotChartID { publishQuickActions() }
        if hasOpenDetail {
            if home.memoryResource(id: number) != nil { publishFeed() }
            retainReferencedSongs()
            syncCachedSongs(home.cachedSongs, home: home, preferAsync: home.cachedSongs.count > 120)
            refreshRetainedArtwork(contentChanged: true)
        } else {
            schedulePublish()
        }
    }

    func syncCachedSongs(_ values: [NeteaseMusicSong], home: NeteaseHomeStore?, preferAsync: Bool) {
        let session = home?.sessionRevision
        let currentOwner = owner
        let likedIDs = account.music?.likedIDs ?? []
        let likedAt = account.music?.likedAt ?? [:]
        let version = CatalogVersion(session: session, revision: home?.songCatalogRevision)
        if projectedCatalog == version, preferAsync || cachedSongsPublishTask == nil {
            guard cachedSongsPublishTask == nil,
                  projectedLikedIDs != likedIDs || projectedLikedAt != likedAt else { return }
            commitCachedSongs(values, index: artworkSongIndex,
                              home: home, likedIDs: likedIDs, likedAt: likedAt)
            return
        }
        projectedCatalog = version
        if values.count > 120, preferAsync, let home, home.userID == effectiveOwnerID {
            cachedSongsPublishTask?.cancel()
            cachedSongsGeneration &+= 1
            let generation = cachedSongsGeneration
            cachedSongsPublishTask = Task { @MainActor [weak self] in
                let prepared = await Task.detached(priority: .userInitiated) {
                    var built = ArtworkReverseIndex<Int64, NeteaseMusicSong>()
                    built.replaceAll(values, id: \.id, url: \.artworkURL)
                    return built
                }.value
                guard let self, !Task.isCancelled, self.cachedSongsGeneration == generation,
                      let currentHome = self.account.home, currentHome.sessionRevision == session,
                      currentHome.userID == self.effectiveOwnerID,
                      self.owner == currentOwner else { return }
                self.cachedSongsPublishTask = nil
                self.commitCachedSongs(values, index: prepared, home: currentHome,
                                       likedIDs: self.account.music?.likedIDs ?? [],
                                       likedAt: self.account.music?.likedAt ?? [:])
            }
            return
        }
        cachedSongsPublishTask?.cancel()
        cachedSongsPublishTask = nil
        cachedSongsGeneration &+= 1
        var index = ArtworkReverseIndex<Int64, NeteaseMusicSong>()
        index.replaceAll(values, id: \.id, url: \.artworkURL)
        commitCachedSongs(values, index: index, home: home, likedIDs: likedIDs, likedAt: likedAt)
    }

    private func commitCachedSongs(_ values: [NeteaseMusicSong],
                                   index: ArtworkReverseIndex<Int64, NeteaseMusicSong>,
                                   home: NeteaseHomeStore?,
                                   likedIDs: Set<Int64>,
                                   likedAt: [Int64: Date]) {
        projectedLikedIDs = likedIDs
        projectedLikedAt = likedAt
        artworkSongIndex = index
        let uniqueURLs = index.uniqueURLs
        let revision = home?.sessionRevision
        let cachedCovers: [URL: URL]
        if let home {
            var resolved: [URL: URL] = [:]
            resolved.reserveCapacity(uniqueURLs.count)
            for remote in uniqueURLs {
                if let file = home.cachedArtworkURL(remote: remote) {
                    resolved[remote] = file
                    recordKnownArtworkFile(remote: remote, file: file)
                }
            }
            cachedCovers = resolved
        } else {
            cachedCovers = [:]
        }
        var songs: [LibrarySongItem] = []
        songs.reserveCapacity(values.count)
        var liveIDs = Set<Int64>()
        liveIDs.reserveCapacity(values.count)
        for value in values {
            liveIDs.insert(value.id)
            let favorite = account.songFavorite(value.id, owner: owner.flatMap(Int64.init)) ?? .unliked
            let coverURL = value.artworkURL.flatMap { cachedCovers[$0] }
            let item = projectionCache.project(
                value,
                owner: owner,
                revision: revision,
                isFavorite: favorite.isFavorite,
                favoriteAddedAt: favorite.addedAt,
                cachedArtworkURL: coverURL
            ) {
                mapSong(value, cachedCovers: cachedCovers)
            }
            songs.append(item)
        }
        projectionCache.prune(keeping: liveIDs)
        if cachedSongs != songs {
            cachedSongs = songs
            cachedSongIndices = Dictionary(uniqueKeysWithValues: songs.indices.map { (songs[$0].id, $0) })
            container.songLibrary.replaceExternalSongs(songs)
        }
    }

    func refreshRetainedArtwork(contentChanged: Bool = false) {
        guard let home = account.home, let owner, home.userID == effectiveOwnerID else {
            retainedArtworkIDs = []; retainedArtworkSession = nil
            return
        }
        let ids = Set(container.playlistLibrary.playlists.filter { $0.sourceOwnerID == owner }.map(\.id))
        guard contentChanged || retainedArtworkSession != home.sessionRevision || retainedArtworkIDs != ids else { return }
        retainedArtworkIDs = ids
        retainedArtworkSession = home.sessionRevision
        Self.updateRetainedArtwork(in: container.playlistLibrary, home: home, owner: owner)
    }

    private func scheduleArtworkPublish(_ urls: Set<URL>) {
        guard let home = account.home, home.userID == effectiveOwnerID else { return }
        let session = home.sessionRevision
        artworkBatcher.enqueue(urls, session: session,
            isCurrent: { [weak self] in self?.account.home === home && home.sessionRevision == session },
            publish: { [weak self] in self?.publishArtwork($0) })
    }

    private func publishArtwork(_ urls: Set<URL>) {
        guard let home = account.home, home.userID == effectiveOwnerID,
              owner == effectiveOwnerID.map(String.init) else { return }
        var songs: [String: LibrarySongItem] = [:]
        for value in artworkSongIndex.values(matching: urls) {
            let item = makeSong(value)
            songs[item.id] = item
        }
        var covers: [String: Artwork] = [:]
        for (id, value) in loaded {
            if id.hasPrefix("home:playlist:"), let number = Int64(id.split(separator: ":").last ?? ""),
               let detail = home.cachedDetail(id: number) {
                let isChart = home.isChartPlaylist(id: number, playlist: detail.playlist)
                if !isChart, let preservedRemote = preservedEntryArtwork[id]?.remoteURL {
                    if urls.contains(preservedRemote) {
                        let cover = artwork(preservedRemote)
                        if value.item.artwork != cover { loaded[id]?.item.artwork = cover; covers[id] = cover }
                    }
                } else if (preservesOriginalArtworkRouteIDs.contains(id)
                    || RadarPlaylistTheme.match(title: detail.playlist.title, creator: detail.playlist.creator, category: home.officialPlaylistCategory(id: number)) == nil),
                    let remote = detail.displayArtworkURL(ownerID: home.userID, isChart: isChart), urls.contains(remote) {
                    let cover = artwork(remote)
                    if value.item.artwork != cover { loaded[id]?.item.artwork = cover; covers[id] = cover }
                }
            }
            if id.hasPrefix("home:daily:") || id.hasPrefix("home:style-daily:"), let remote = value.songs.first?.artworkURL, urls.contains(remote) {
                let cover = artwork(remote)
                if value.item.artwork != cover { loaded[id]?.item.artwork = cover; covers[id] = cover }
            }
            value.forEachSong(matching: urls) { song in
                let item = makeSong(song)
                songs[item.id] = item
            }
        }
        if queueArtworkBindings?.revision != player.queueRevision {
            var byRemoteURL: [URL: [Int]] = [:]
            var byFileURL: [URL: [Int]] = [:]
            var byOnlineSongID: [Int64: [Int]] = [:]
            for index in player.occurrences.indices {
                let queued = player.occurrences[index].song
                if let id = queued.artwork.loadID,
                   let key = DeferredArtworkKey(rawValue: id),
                   key.domain == .home,
                   let remote = key.remoteURL {
                    byRemoteURL[remote, default: []].append(index)
                }
                let fileURL: URL?
                if let existing = queued.artworkURL { fileURL = existing }
                else if case .file(let existing) = queued.artwork { fileURL = existing }
                else { fileURL = nil }
                if let fileURL, fileURL.isFileURL {
                    byFileURL[fileURL.standardizedFileURL, default: []].append(index)
                }
                if let songID = queued.onlineSongID {
                    byOnlineSongID[songID, default: []].append(index)
                }
            }
            queueArtworkBindings = QueueArtworkBindings(
                revision: player.queueRevision,
                byRemoteURL: byRemoteURL,
                byFileURL: byFileURL,
                byOnlineSongID: byOnlineSongID
            )
        }
        knownSessionRevisions.insert(home.sessionRevision.uuidString)
        for remote in urls {
            if let file = home.cachedArtworkURL(remote: remote) {
                recordKnownArtworkFile(remote: remote, file: file)
                let indices = queueArtworkBindings?.byRemoteURL[remote] ?? []
                for index in indices where player.occurrences.indices.contains(index) {
                    let queued = player.occurrences[index].song
                    guard queued.onlineOwnerID == owner || queued.onlineOwnerID == nil else { continue }
                    var replacement = queued
                    replacement.artwork = .file(file)
                    replacement.artworkURL = file
                    songs[queued.id] = replacement
                }
            } else {
                var candidateIndices: [Int] = []
                if let evictedFile = knownRemoteToFile.removeValue(forKey: remote) {
                    knownFileToRemote.removeValue(forKey: evictedFile)
                    if let matches = queueArtworkBindings?.byFileURL[evictedFile] {
                        candidateIndices.append(contentsOf: matches)
                    }
                }
                if let matches = queueArtworkBindings?.byRemoteURL[remote] {
                    candidateIndices.append(contentsOf: matches)
                }
                for value in artworkSongIndex.values(matching: [remote]) {
                    if let matches = queueArtworkBindings?.byOnlineSongID[value.id] {
                        candidateIndices.append(contentsOf: matches)
                    }
                }
                var seenIndices = Set<Int>()
                for index in candidateIndices where seenIndices.insert(index).inserted && player.occurrences.indices.contains(index) {
                    let queued = player.occurrences[index].song
                    guard songs[queued.id] == nil,
                          queued.onlineOwnerID == owner || queued.onlineOwnerID == nil else { continue }
                    var replacement = queued
                    replacement.artwork = artwork(remote, placeholder: .missing)
                    replacement.artworkURL = nil
                    songs[queued.id] = replacement
                }
            }
        }
        player.updateArtwork(songs)
        if !songs.isEmpty {
            queueArtworkBindings = nil
            for key in heroStationSessions.keys {
                guard var session = heroStationSessions[key] else { continue }
                var changed = false
                for idx in session.songs.indices {
                    if let replacement = songs[session.songs[idx].id] {
                        changed = session.songs[idx].publishArtwork(from: replacement) || changed
                    }
                }
                if changed { heroStationSessions[key] = session }
            }
        }
        feedPlaylistCovers.publish(filesFor: urls, session: home.sessionRevision) { self.artwork($0) }
        heroPlaylistCovers.publish(filesFor: urls, session: home.sessionRevision) { self.artwork($0) }
        for url in urls {
            for resource in feedArtwork[url] ?? [] { resource.update(artwork(url)) }
            for resource in heroArtwork[url] ?? [] { resource.update(artwork(url)) }
        }
        for item in model.quickActions {
            let action = item.action.neteaseAction
            if let url = home.quickActionArtwork(action), urls.contains(url) {
                item.$artwork.update(artwork(url))
            }
        }
        var shouldRefreshRibbonPalettes = false
        for action in [HomeQuickAction.dailySongs, .styleDailySongs] {
            if let url = home.quickActionArtwork(action.neteaseAction), urls.contains(url) {
                shouldRefreshRibbonPalettes = true
            }
        }
        if shouldRefreshRibbonPalettes {
            publishQuickActions()
        }
        for entry in heroDeckModel.items {
            switch entry {
            case .quickAction(let item):
                let action = item.action.neteaseAction
                if let url = home.quickActionArtwork(action), urls.contains(url) {
                    item.$artwork.update(artwork(url))
                }
            case .similarArtists(let card):
                if case .file(let fileURL) = card.portraits.first?.artwork {
                    SimilarArtistCardPaletteCache.preheat(fileURL: fileURL)
                }
            case .coverCard, .similarSongs, .radarPlaylist, .placeholder:
                break
            }
        }
        detailLibrary.updateArtwork(songs: songs, playlists: covers)
        if let owner {
            Self.updateRetainedArtwork(in: container.playlistLibrary, home: home, owner: owner, urls: urls, songs: songs)
        }
        for (id, replacement) in songs {
            if let index = cachedSongIndices[id], cachedSongs.indices.contains(index) {
                cachedSongs[index].publishArtwork(from: replacement)
            }
            if let feedSong = heroDeckModel.feedSongsByID[id] {
                feedSong.publishArtwork(from: replacement)
                heroDeckModel.feedSongsByID[id] = container.resolvingFavorite(feedSong)
            }
        }
        container.songLibrary.updateOnlineArtwork(songs, source: "home")
    }
}
