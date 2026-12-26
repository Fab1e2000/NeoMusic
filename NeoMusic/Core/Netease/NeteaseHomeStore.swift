import Foundation
import Observation

@MainActor @Observable final class NeteaseHomeStore {
    enum RetrySource: String, CaseIterable, Hashable, Sendable {
        case feed, recommendations, charts, followedReleases, newSongs
    }

    struct HeroReleaseCandidate: Equatable, Sendable {
        let resource: NeteaseHomeFeed.Resource
        let isFollowedArtist: Bool
    }

    var userID: Int64?
    var recommendations: [NeteaseMusicPlaylist] = []
    var feed: NeteaseHomeFeed? {
        didSet {
            cachedDisplayBlocks = nil
            cachedPlaylistCategories = nil
            cachedChartIDs = nil
        }
    }
    var feedError: String?
    var charts: NeteaseHomeFeed.Block? {
        didSet { cachedChartIDs = nil }
    }
    var followedReleases: NeteaseHomeFeed.Block?
    var chartsError: String?
    var followedReleasesError: String?
    private(set) var newSongs: NeteaseHomeFeed.Block?
    private(set) var newSongsError: String?
    private(set) var refreshingSources: Set<RetrySource> = []
    var quickActionStates: [NeteaseHomeQuickAction: NeteaseHomeQuickActionState] = [:]

    var heroCards: [NeteaseHomeFeed.HeroCard] {
        feed?.heroCards ?? []
    }

    @ObservationIgnored private var cachedChartIDs: Set<Int64>?
    @ObservationIgnored private var cachedDisplayBlocks: [NeteaseHomeFeed.Block]?

    private var officialChartIDSet: Set<Int64> {
        // Read observable inputs even on cache hits so SwiftUI tracks subsequent changes.
        let charts = charts
        _ = feed
        if let cachedChartIDs { return cachedChartIDs }
        var ids = Set<Int64>()
        for resource in charts?.resources ?? [] {
            if let id = resource.numericID, id > 0 { ids.insert(id) }
        }
        for id in rankPlaylistIDs {
            ids.insert(id)
        }
        cachedChartIDs = ids
        return ids
    }

    var rankPlaylistIDs: [Int64] {
        var ids: [Int64] = []
        var seen = Set<Int64>()
        for block in feed?.blocks ?? [] where block.category == .charts {
            for resource in block.resources where ["list", "playlist"].contains(resource.resourceType?.lowercased() ?? "") {
                if let id = resource.numericID, id > 0, seen.insert(id).inserted {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    func isChartPlaylist(id: Int64, playlist: NeteaseMusicPlaylist? = nil) -> Bool {
        if officialChartIDSet.contains(id) { return true }
        return (playlist ?? cache.details[id]?.playlist)?.isOfficialChart == true
    }

    private func recommendRankCoverURL(id: Int64) -> URL? {
        for block in feed?.blocks ?? [] where block.blockCode == "PAGE_RECOMMEND_RANK" {
            for resource in block.resources where resource.numericID == id {
                if let url = resource.artworkURL { return url }
            }
        }
        return nil
    }

    func chartFirstSongArtworkURL(id: Int64, detail: NeteasePlaylistDetail? = nil, recommendRankFallback: URL? = nil) -> URL? {
        if let firstSongCover = (detail ?? cache.details[id])?.songs.first(where: { $0.artworkURL != nil })?.artworkURL {
            return firstSongCover
        }
        return recommendRankFallback ?? recommendRankCoverURL(id: id)
    }

    func resolvedPlaylistArtworkURL(
        id: Int64,
        detail: NeteasePlaylistDetail? = nil,
        fallback: URL? = nil,
        isRecommendRankFallback: Bool = false
    ) -> URL? {
        let resolvedDetail = detail ?? cache.details[id]
        if isChartPlaylist(id: id, playlist: resolvedDetail?.playlist) {
            return chartFirstSongArtworkURL(
                id: id,
                detail: resolvedDetail,
                recommendRankFallback: isRecommendRankFallback ? fallback : nil
            )
        }
        return fallback ?? resolvedDetail?.playlist.artworkURL
    }

    var displayFeedBlocks: [NeteaseHomeFeed.Block] {
        let feed = feed
        if let cachedDisplayBlocks { return cachedDisplayBlocks }
        var working: [NeteaseHomeFeed.Block] = []
        var seenIdentities = Set<String>()
        for raw in feed?.blocks ?? [] {
            for block in raw.expandedMusicBlocks where block.hasDisplayableResources {
                if seenIdentities.insert(block.contentIdentity).inserted {
                    if block.category == .charts, let creatives = block.creatives {
                        let isRecommendRank = block.blockCode == "PAGE_RECOMMEND_RANK"
                        let normalizedCreatives = creatives.map { creative -> NeteaseHomeFeed.Creative in
                            let updatedResources = (creative.resources ?? []).map { resource -> NeteaseHomeFeed.Resource in
                                guard ["list", "playlist"].contains(resource.resourceType?.lowercased() ?? ""),
                                      let id = resource.numericID, id > 0 else {
                                    return resource
                                }
                                let firstSongCover = chartFirstSongArtworkURL(
                                    id: id,
                                    recommendRankFallback: isRecommendRank ? resource.artworkURL : nil
                                )?.absoluteString
                                return resource.replacingImage(firstSongCover)
                            }
                            return NeteaseHomeFeed.Creative(
                                creativeId: creative.creativeId,
                                creativeType: creative.creativeType,
                                uiElement: creative.uiElement,
                                resources: updatedResources
                            )
                        }
                        working.append(NeteaseHomeFeed.Block(
                            blockCode: block.blockCode,
                            uiElement: block.uiElement,
                            creatives: normalizedCreatives
                        ))
                    } else {
                        working.append(block)
                    }
                }
            }
        }
        cachedDisplayBlocks = working
        return working
    }

    var heroReleaseCandidates: [HeroReleaseCandidate] {
        var candidates: [HeroReleaseCandidate] = []
        var seenAlbumIDs = Set<Int64>()

        let followedSources: [NeteaseHomeFeed.Block] = [
            followedReleases,
            (feed?.blocks ?? []).first { $0.blockCode == "HOMEPAGE_BLOCK_OLD_SUBSCRIBE_ARTIST_NEW" }
        ].compactMap { $0 }

        for block in followedSources {
            for resource in block.resources where resource.isDisplayable && resource.resourceType?.lowercased() == "album" {
                guard let id = resource.numericID, id > 0, seenAlbumIDs.insert(id).inserted else { continue }
                candidates.append(.init(resource: resource, isFollowedArtist: true))
                if candidates.count >= 2 { return candidates }
            }
        }

        for block in displayFeedBlocks where block.blockCode.hasPrefix("HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG") {
            for resource in block.resources where resource.isDisplayable && resource.resourceType?.lowercased() == "album" {
                guard let id = resource.numericID, id > 0, seenAlbumIDs.insert(id).inserted else { continue }
                candidates.append(.init(resource: resource, isFollowedArtist: false))
                if candidates.count >= 2 { return candidates }
            }
        }
        return candidates
    }

    var heroFeaturedPlaylists: [NeteaseHomeFeed.Resource] {
        var result: [NeteaseHomeFeed.Resource] = []
        var seenIDs = Set<Int64>()
        let preferredBlocks = displayFeedBlocks.filter {
            $0.blockCode != NeteaseMemoryPlaylist.blockCode
                && ($0.category == .recommendedPlaylists || $0.category == .radarPlaylists || $0.category == .scenePlaylists)
        }
        for block in preferredBlocks {
            for resource in block.resources where resource.isDisplayable && ["list", "playlist"].contains(resource.resourceType?.lowercased() ?? "") {
                guard let id = resource.numericID, id > 0, id != hotChartID, seenIDs.insert(id).inserted else { continue }
                result.append(resource)
                if result.count >= 2 { return result }
            }
        }
        return result
    }

    var fallbackSimilarSeedSong: NeteaseMusicSong? {
        guard userID != nil else { return nil }
        if let seedID = likedSeedID, let liked = likedSongs[seedID], liked.id > 0, !liked.unavailable {
            return liked
        }
        if let dailyTrack = currentDailySnapshot?.songs.first(where: { $0.id > 0 && !$0.unavailable }) {
            return dailyTrack
        }
        for block in displayFeedBlocks where block.shelfKind == .songs {
            if let feedTrack = block.resources.compactMap(\.song).first(where: { $0.id > 0 && !$0.unavailable }) {
                return feedTrack
            }
        }
        return nil
    }

    var daily: NeteaseDailySnapshot?
    var styleDaily: NeteaseStyleDailySnapshot?
    var styleCategories: [NeteaseStyleCategory] = []
    var isSwitchingStyleTag = false
    var recommendationsError: String?
    var dailyError: String?
    var styleDailyError: String?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onDetailChange: ((Int64) -> Void)?
    @ObservationIgnored var onArtworkChange: ((Set<URL>) -> Void)?
    var sessionRevision: UUID { generation }
    var isReady: Bool { restored }
    @ObservationIgnored var credential: NeteaseCredential?
    @ObservationIgnored let client: NeteaseMusicClient
    @ObservationIgnored let dailyHistoryDirectory: URL
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    var generation: UUID { sessionScope.revision }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored var dailyRefresh: (day: String, task: Task<Void, Never>)?
    @ObservationIgnored private var refreshID: UUID?
    @ObservationIgnored private var refreshIsForced = false
    @ObservationIgnored private var sourceTasks: [RetrySource: Task<Void, Never>] = [:]
    @ObservationIgnored private var sourceTaskIDs: [RetrySource: UUID] = [:]
    var likedPlaylistID: Int64?
    @ObservationIgnored var likedSongIDs: Set<Int64> = []
    @ObservationIgnored var likedSeedID: Int64?
    @ObservationIgnored var likedSongs: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored var quickActionTasks: [NeteaseHomeQuickAction: Task<NeteaseHomeQuickActionResult, Error>] = [:]
    @ObservationIgnored var similarArtistTasks: [String: Task<[NeteaseMusicSong], Error>] = [:]
    var similarArtistStates: [String: NeteaseHomeQuickActionState] = [:]
    @ObservationIgnored var actionSongs: [NeteaseMusicSong] = []
    @ObservationIgnored var referencedSongs: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored var roamingTask: Task<RoamingCache, Error>?
    @ObservationIgnored var roamingWaiters: Set<UUID> = []
    @ObservationIgnored var roamingCache: RoamingCache?
    struct RoamingCache: Codable, Sendable {
        let id: UUID
        let songs: [NeteaseMusicSong]
        let date: Date
        var consumed = false
    }
    @ObservationIgnored var detailTasks: [Int64: Task<NeteasePlaylistDetail, Error>] = [:]
    @ObservationIgnored var queueArtworkTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let artworkLoader: ScopedArtworkLoader
    @ObservationIgnored let cacheWriter: KeyedPageCacheWriter
    var artworkCache: NeteaseArtworkCache { artworkLoader.cache }
    @ObservationIgnored let pageCache: NeteasePageCache
    @ObservationIgnored var cache = Cache()
    private(set) var detailsRevision: UInt64 = 0
    var cachedDetails: [Int64: NeteasePlaylistDetail] {
        _ = detailsRevision
        return cache.details
    }
    var restored = false
    @ObservationIgnored var refreshedDetails: [Int64: Date] = [:]
    @ObservationIgnored private var lastRefresh: Date?
    @ObservationIgnored private(set) var songCatalogRevision: UInt64 = 0
    @ObservationIgnored var songCatalog: [NeteaseMusicSong] = [] {
        didSet { if oldValue != songCatalog { songCatalogRevision &+= 1 } }
    }
    struct Cache: Codable, Sendable {
        var recommendations: [NeteaseMusicPlaylist] = []
        var snapshots: [String: NeteaseDailySnapshot] = [:]
        var details: [Int64: NeteasePlaylistDetail] = [:]
    }
    let now: @MainActor () -> Date

    init(client: NeteaseMusicClient = NeteaseMusicClient(), directory: URL? = nil, cacheDirectory: URL? = nil,
         artworkSession: URLSession? = nil, artworkCache: NeteaseArtworkCache? = nil,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.now = now
        self.client = client
        let archiveLocation = directory ?? AppStoragePaths.legacyNeteaseHome
        dailyHistoryDirectory = directory.map(AppStoragePaths.dailyHistory(in:)) ?? AppStoragePaths.neteaseDailyHistory
        let cacheLocation = cacheDirectory ?? directory ?? AppStoragePaths.neteaseHomeCache
        pageCache = NeteasePageCache(directory: cacheLocation,
                                     legacyDirectoryToDiscard: archiveLocation)
        let artwork = artworkCache ?? ((artworkSession != nil || directory != nil || cacheDirectory != nil) ? NeteaseArtworkCache(directory: cacheLocation.appendingPathComponent("Artwork"), session: artworkSession) : .shared)
        artworkLoader = ScopedArtworkLoader(cache: artwork, session: sessionScope)
        cacheWriter = KeyedPageCacheWriter(cache: pageCache, session: sessionScope)
        artworkLoader.scope = { [weak self] in self?.scope }
        artworkLoader.isReady = { [weak self] in self?.restored == true }
        artworkLoader.onChange = { [weak self] in self?.onArtworkChange?($0) }
    }
    nonisolated static let shanghaiCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()

    nonisolated static func day(_ date: Date = Date()) -> String {
        let components = shanghaiCalendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        let mPrefix = month < 10 ? "0" : ""
        let dPrefix = day < 10 ? "0" : ""
        return "\(year)-\(mPrefix)\(month)-\(dPrefix)\(day)"
    }
    var scope: String { userID.map(String.init) ?? "public" }
    func setDetail(_ detail: NeteasePlaylistDetail, id: Int64) {
        cache.details[id] = detail
        detailsRevision &+= 1
        // Chart covers come from the first song in the corresponding playlist.
        if officialChartIDSet.contains(id) { cachedDisplayBlocks = nil }
    }

    private struct RestoredHome: Sendable {
        let recommendations: [NeteaseMusicPlaylist]
        let daily: NeteaseDailySnapshot?
        let styleDaily: NeteaseStyleDailySnapshot?
        let categories: [NeteaseStyleCategory]
        let feed: NeteaseHomeFeed?
        let charts: NeteaseHomeFeed.Block?
        let followed: NeteaseHomeFeed.Block?
        let newSongs: NeteaseHomeFeed.Block?
        let roaming: RoamingCache?
    }

    @concurrent private static func restoreHome(from pages: NeteasePageCache, scope: String,
                                                date: String, signedIn: Bool) async -> RestoredHome {
        var keys = ["recommendations", "feed", "home-charts", "home-new-songs"]
        if signedIn {
            keys += ["daily:" + date, "style-daily:" + date, "style-categories", "home-followed", "home-roaming"]
        }
        let data = (try? await pages.loadRawBatch(scope: scope, keys: keys)) ?? [:]
        let decoder = JSONDecoder()
        func decode<T: Decodable>(_ key: String) -> T? {
            guard !Task.isCancelled, let payload = data[key] else { return nil }
            return try? decoder.decode(T.self, from: payload)
        }
        return RestoredHome(
            recommendations: decode("recommendations") ?? [],
            daily: decode("daily:" + date),
            styleDaily: decode("style-daily:" + date),
            categories: decode("style-categories") ?? [],
            feed: decode("feed"),
            charts: decode("home-charts"),
            followed: decode("home-followed"),
            newSongs: decode("home-new-songs"),
            roaming: decode("home-roaming")
        )
    }

    @concurrent private static func restorePlaylistDetails(
        ids: [Int64],
        from pages: NeteasePageCache,
        scope: String
    ) async -> [Int64: NeteasePlaylistDetail] {
        guard !ids.isEmpty, !Task.isCancelled else { return [:] }
        let keys = ids.map { "playlist:\($0)" }
        let raw = (try? await pages.loadRawBatch(scope: scope, keys: keys)) ?? [:]
        let decoder = JSONDecoder()
        var decoded: [Int64: NeteasePlaylistDetail] = [:]
        decoded.reserveCapacity(raw.count)
        for id in ids {
            guard !Task.isCancelled else { return [:] }
            guard let payload = raw["playlist:\(id)"] else { continue }
            if let detail = try? decoder.decode(NeteasePlaylistDetail.self, from: payload) {
                decoded[id] = detail
            }
        }
        return decoded
    }

    func activate(_ session: NeteaseSavedSession?, refresh: Bool = true) async {
        guard !Task.isCancelled else { return }
        if !restored || userID != session?.profile.userID || credential != session?.credential {
            let revision = sessionScope.advance()
            var pending = SessionTaskBag()
            artworkLoader.takePending(into: &pending)
            cacheWriter.takePending(into: &pending)
            dailyRefresh = nil
            refreshTask = nil; refreshID = nil; sourceTasks = [:]; sourceTaskIDs = [:]; refreshingSources = []
            quickActionTasks = [:]; similarArtistTasks = [:]; roamingTask = nil; roamingCache = nil
            quickActionStates = [:]; similarArtistStates = [:]; likedPlaylistID = nil; likedSongIDs = []; likedSeedID = nil; likedSongs = [:]; actionSongs = []; referencedSongs = [:]
            detailTasks = [:]; queueArtworkTasks = [:]
            userID = nil; credential = nil; restored = false
            cache = Cache(); detailsRevision &+= 1; recommendations = []; daily = nil; styleDaily = nil; styleCategories = []; isSwitchingStyleTag = false
            songCatalog = []; feed = nil; feedError = nil
            charts = nil; followedReleases = nil; chartsError = nil; followedReleasesError = nil
            newSongs = nil; newSongsError = nil
            refreshedDetails = [:]; lastRefresh = nil
            recommendationsError = nil; dailyError = nil; styleDailyError = nil; onChange?()
            await sessionScope.cancelAndDrain(pending).value
            guard revision == generation, !Task.isCancelled else { return }
            userID = session?.profile.userID; credential = session?.credential
            let owner = scope, date = Self.day(now()), signedIn = userID != nil
            let home = await Self.restoreHome(from: pageCache, scope: owner, date: date, signedIn: signedIn)
            guard revision == generation, !Task.isCancelled else { return }
            var snapshots: [String: NeteaseDailySnapshot] = [:]
            if let today = home.daily, Self.matches(today, key: date) {
                snapshots[date] = today
                snapshots[today.id] = today
            }
            cache = Cache(recommendations: home.recommendations, snapshots: snapshots)
            feed = home.feed
            charts = home.charts
            followedReleases = home.followed
            newSongs = home.newSongs
            roamingCache = home.roaming
            if let todayStyle = home.styleDaily, todayStyle.date == date {
                styleDaily = todayStyle
            }
            styleCategories = home.categories
            recommendations = cache.recommendations
            daily = userID == nil ? nil : cache.snapshots[Self.day(now())]
            let missingRestoreIDs = Array(
                Set([hotChart?.numericID, radarPlaylist?.numericID, heroRadarPlaylistID].compactMap { $0 } + memoryPlaylistIDs + rankPlaylistIDs)
                    .filter { cache.details[$0] == nil }
            )
            let details = await Self.restorePlaylistDetails(ids: missingRestoreIDs, from: pageCache, scope: owner)
            guard revision == generation, !Task.isCancelled else { return }
            // A concurrent foreground request may already have installed fresher data.
            var inserted: [Int64] = []
            for (id, detail) in details where cache.details[id] == nil {
                setDetail(detail, id: id)
                inserted.append(id)
            }
            rebuildSongCatalog()
            restored = true
            onChange?()
            for id in inserted { onDetailChange?(id) }
            requestDisplayedArtwork()
            requestArtwork(daily?.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL) ?? [], notifyCached: false, demand: .prefetch)
        }
        if refresh { await self.refresh(force: false) }
    }

    func refreshMissingDailyOnForeground() async {
        guard restored, let credential, currentDailySnapshot?.songs.isEmpty != false,
              refreshTask == nil, quickActionTasks[.dailySongs] == nil else { return }
        await refreshDaily(credential: credential, revision: generation)
    }

    func refresh(force: Bool = true) async {
        let interval = PerformanceDiagnostics.begin("HomeRefresh")
        defer { PerformanceDiagnostics.end("HomeRefresh", interval) }
        guard !Task.isCancelled else { return }
        let revision = generation
        if let pending = refreshTask {
            if !force || refreshIsForced {
                await pending.value
                return
            }
            pending.cancel()
            await pending.value
            guard generation == revision, !Task.isCancelled else { return }
            if let replacement = refreshTask { await replacement.value; return }
        }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 300, userID == nil || daily?.date == Self.day(now()) { return }
        let credential = credential, id = UUID()
        refreshID = id; refreshIsForced = force
        let task = sessionScope.task { [self] in
            async let daily: Void = refreshDaily(credential: credential, revision: revision)
            async let styleDaily: Void = refreshStyleDaily(credential: credential, revision: revision)
            async let styleConfigs: Void = refreshStyleCategoriesIfNeeded(credential: credential, revision: revision, force: force)
            async let feed: Void = refreshSource(.feed, credential: credential, revision: revision, force: force)
            async let charts: Void = refreshSource(.charts, credential: credential, revision: revision, force: force)
            async let roaming: Void = refreshRoaming(force: force)
            await feed
            async let feedPreviews: Void = refreshFeedPreviewCovers(revision: revision, force: force)
            async let followedFallback: Void = refreshFollowedFallbackIfNeeded(credential: credential, revision: revision, force: force)
            await charts
            if revision == generation, !Task.isCancelled {
                await refreshChartPreviewCovers(force: force)
            }
            _ = await (feedPreviews, followedFallback, daily, styleDaily, styleConfigs, roaming)
            if revision == generation, refreshID == id {
                refreshTask = nil; refreshID = nil
                if !Task.isCancelled, dailyError == nil, feedError == nil { lastRefresh = Date() }
            }
        }
        refreshTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func refreshFollowedFallbackIfNeeded(credential: NeteaseCredential?, revision: UUID, force: Bool) async {
        guard revision == generation, !Task.isCancelled,
              feedError == nil, feed?.heroCards?.isEmpty != false else { return }
        await refreshSource(.followedReleases, credential: credential, revision: revision, force: force)
    }

    func retry(_ source: RetrySource) async {
        guard !Task.isCancelled else { return }
        let revision = generation
        let shouldRetryFailedFeedDuringRefresh = source == .feed
            && feedError != nil
            && !refreshingSources.contains(.feed)
        if let refreshTask, !refreshTask.isCancelled, !shouldRetryFailedFeedDuringRefresh {
            await refreshTask.value
            return
        }
        await refreshSource(source, credential: credential, revision: revision, force: true)
        guard source == .feed, revision == generation, !Task.isCancelled, feedError == nil else { return }
        async let feedPreviews: Void = refreshFeedPreviewCovers(revision: revision, force: false)
        async let chartPreviews: Void = refreshChartPreviewCovers(force: false)
        _ = await (feedPreviews, chartPreviews)
        guard revision == generation, !Task.isCancelled else { return }
        if dailyError == nil, feedError == nil {
            lastRefresh = Date()
        }
    }

    private func refreshSource(_ source: RetrySource, credential: NeteaseCredential?, revision: UUID, force: Bool) async {
        while let pending = sourceTasks[source] {
            await pending.value
            if !pending.isCancelled || Task.isCancelled || generation != revision { return }
        }
        guard generation == revision, !Task.isCancelled else { return }
        let id = UUID()
        sourceTaskIDs[source] = id
        refreshingSources.insert(source)
        let task = sessionScope.task { [self] in
            defer {
                if generation == revision, sourceTaskIDs[source] == id {
                    sourceTasks[source] = nil; sourceTaskIDs[source] = nil
                    refreshingSources.remove(source)
                    onChange?()
                }
            }
            guard generation == revision, !Task.isCancelled else { return }
            switch source {
            case .feed: await refreshFeed(credential: credential, revision: revision, force: force)
            case .recommendations: await refreshRecommendations(credential: credential, revision: revision)
            case .charts: await refreshCharts(credential: credential, revision: revision)
            case .followedReleases: await refreshFollowed(credential: credential, revision: revision)
            case .newSongs: await refreshNewSongs(credential: credential, revision: revision)
            }
        }
        sourceTasks[source] = task
        onChange?()
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func updateLikedSongs(playlistID: Int64?, songs: [NeteaseMusicSong], likedAt: [Int64: Date], likedIDs: Set<Int64>, orderedLikedIDs: [Int64] = []) {
        guard userID != nil else { return }
        let previousSeedID = likedSeedID
        let previousSeedArtwork = previousSeedID.flatMap { likedSongs[$0]?.artworkURL }
        likedPlaylistID = playlistID
        likedSongs = Dictionary(songs.filter { $0.id > 0 && !$0.unavailable }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unavailable = Set(songs.filter(\.unavailable).map(\.id))
        let availableIDs = likedIDs.filter { $0 > 0 && !unavailable.contains($0) }
        let datedSeed = likedAt.filter { availableIDs.contains($0.key) }.max { $0.value < $1.value }?.key
        likedSongIDs = availableIDs
        likedSeedID = datedSeed ?? orderedLikedIDs.first(where: { availableIDs.contains($0) })
            ?? likedSeedID.flatMap { availableIDs.contains($0) ? $0 : nil }
        let currentSeedArtwork = likedSeedID.flatMap { likedSongs[$0]?.artworkURL }
        if previousSeedID != likedSeedID || previousSeedArtwork != currentSeedArtwork {
            if let currentSeedArtwork { requestArtwork([currentSeedArtwork]) }
        }
    }

    func loadLikedSeed(credential: NeteaseCredential) async throws -> NeteaseMusicSong {
        var seedID = likedSeedID
        if seedID == nil {
            guard !likedSongIDs.isEmpty else { throw NeteaseHomeActionError.noLikedSongs }
            guard let playlistID = likedPlaylistID else { throw NeteaseHomeActionError.noFavoritePlaylist }
            let detail = try await client.detail(id: playlistID, credential: credential, trackLimit: 1)
            seedID = detail.addedTimes.filter { likedSongIDs.contains($0.key) }.max { $0.value < $1.value }?.key
                ?? detail.orderedTrackIDs.first(where: { likedSongIDs.contains($0) })
            if let seed = detail.songs.first(where: { $0.id == seedID && !$0.unavailable }) { return seed }
        }
        guard let seedID else { throw NeteaseHomeActionError.noLikedSongs }
        if let cached = likedSongs[seedID] { return cached }
        guard let seed = try await client.songs(ids: [seedID], credential: credential).first(where: { $0.id == seedID && !$0.unavailable }) else {
            throw NeteaseHomeActionError.noLikedSongs
        }
        return seed
    }

    private var feedHasNewSongs: Bool {
        feed?.blocks.contains {
            ($0.category == .newSongs || $0.blockCode.hasPrefix("HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG")) && $0.hasDisplayableResources
        } == true
    }

    private func refreshNewSongs(credential: NeteaseCredential?, revision: UUID) async {
        guard !feedHasNewSongs else {
            newSongsError = nil
            return
        }
        do {
            let songs = try await client.newSongs(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            let value = NeteaseHomeSupplemental.block(code: "NEOMUSIC_NEW_SONGS", title: "新歌速递", resources: songs.filter { $0.id > 0 && !$0.unavailable }.map { .init(song: $0) })
            newSongs = value; newSongsError = nil; save(value, key: "home-new-songs"); rebuildSongCatalog(); onChange?(); requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if sessionScope.isCurrent(revision) { newSongsError = error.localizedDescription; onChange?() }
        }
    }

    @ObservationIgnored var cachedPlaylistCategories: [Int64: NeteaseHomeCategory]?
}
