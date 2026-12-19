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

    private(set) var userID: Int64?
    private(set) var recommendations: [NeteaseMusicPlaylist] = []
    private(set) var feed: NeteaseHomeFeed? {
        didSet {
            cachedDisplayBlocks = nil
            cachedPlaylistCategories = nil
            cachedChartIDs = nil
        }
    }
    private(set) var feedError: String?
    private(set) var charts: NeteaseHomeFeed.Block? {
        didSet { cachedChartIDs = nil }
    }
    private(set) var followedReleases: NeteaseHomeFeed.Block?
    private(set) var chartsError: String?
    private(set) var followedReleasesError: String?
    private(set) var newSongs: NeteaseHomeFeed.Block?
    private(set) var newSongsError: String?
    private(set) var refreshingSources: Set<RetrySource> = []
    private(set) var quickActionStates: [NeteaseHomeQuickAction: NeteaseHomeQuickActionState] = [:]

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
        return resolvedDetail?.playlist.artworkURL ?? fallback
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

    private(set) var daily: NeteaseDailySnapshot?
    private(set) var styleDaily: NeteaseStyleDailySnapshot?
    private(set) var styleCategories: [NeteaseStyleCategory] = []
    private(set) var isSwitchingStyleTag = false
    private(set) var recommendationsError: String?
    private(set) var dailyError: String?
    private(set) var styleDailyError: String?
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onDetailChange: ((Int64) -> Void)?
    @ObservationIgnored var onArtworkChange: ((Set<URL>) -> Void)?
    var sessionRevision: UUID { generation }
    var isReady: Bool { restored }
    @ObservationIgnored private var credential: NeteaseCredential?
    @ObservationIgnored private let client: NeteaseMusicClient
    @ObservationIgnored private let dailyHistoryDirectory: URL
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    private var generation: UUID { sessionScope.revision }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshID: UUID?
    @ObservationIgnored private var refreshIsForced = false
    @ObservationIgnored private var sourceTasks: [RetrySource: Task<Void, Never>] = [:]
    @ObservationIgnored private var sourceTaskIDs: [RetrySource: UUID] = [:]
    private var likedPlaylistID: Int64?
    @ObservationIgnored private var likedSongIDs: Set<Int64> = []
    @ObservationIgnored private var likedSeedID: Int64?
    @ObservationIgnored private var likedSongs: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored private var quickActionTasks: [NeteaseHomeQuickAction: Task<NeteaseHomeQuickActionResult, Error>] = [:]
    @ObservationIgnored private var similarArtistTasks: [String: Task<[NeteaseMusicSong], Error>] = [:]
    private(set) var similarArtistStates: [String: NeteaseHomeQuickActionState] = [:]
    @ObservationIgnored private var actionSongs: [NeteaseMusicSong] = []
    @ObservationIgnored private var referencedSongs: [Int64: NeteaseMusicSong] = [:]
    @ObservationIgnored private var roamingTask: Task<RoamingCache, Error>?
    @ObservationIgnored private var roamingCache: RoamingCache?
    private struct RoamingCache: Codable, Sendable {
        let id: UUID
        let songs: [NeteaseMusicSong]
        let date: Date
        var consumed = false
    }
    @ObservationIgnored private var detailTasks: [Int64: Task<NeteasePlaylistDetail, Error>] = [:]
    @ObservationIgnored private var queueArtworkTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let artworkLoader: ScopedArtworkLoader
    @ObservationIgnored private let cacheWriter: KeyedPageCacheWriter
    private var artworkCache: NeteaseArtworkCache { artworkLoader.cache }
    @ObservationIgnored private let pageCache: NeteasePageCache
    @ObservationIgnored private var cache = Cache()
    private var restored = false
    @ObservationIgnored private var refreshedDetails: [Int64: Date] = [:]
    @ObservationIgnored private var lastRefresh: Date?
    @ObservationIgnored private(set) var songCatalogRevision: UInt64 = 0
    @ObservationIgnored private var songCatalog: [NeteaseMusicSong] = [] {
        didSet { if oldValue != songCatalog { songCatalogRevision &+= 1 } }
    }
    private struct Cache: Codable, Sendable {
        var recommendations: [NeteaseMusicPlaylist] = []
        var snapshots: [String: NeteaseDailySnapshot] = [:]
        var details: [Int64: NeteasePlaylistDetail] = [:]
    }
    private let now: @MainActor () -> Date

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
        let artwork = artworkCache ?? artworkSession.map { NeteaseArtworkCache(directory: cacheLocation.appendingPathComponent("Artwork"), session: $0) } ?? .shared
        artworkLoader = ScopedArtworkLoader(cache: artwork, session: sessionScope)
        cacheWriter = KeyedPageCacheWriter(cache: pageCache, session: sessionScope)
        artworkLoader.scope = { [weak self] in self?.scope }
        artworkLoader.isReady = { [weak self] in self?.restored == true }
        artworkLoader.onChange = { [weak self] in self?.onArtworkChange?($0) }
    }
    nonisolated private static let shanghaiCalendar: Calendar = {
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
    private var scope: String { userID.map(String.init) ?? "public" }
    private func setDetail(_ detail: NeteasePlaylistDetail, id: Int64) {
        cache.details[id] = detail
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

    func activate(_ session: NeteaseSavedSession?, refresh: Bool = true) async {
        guard !Task.isCancelled else { return }
        if !restored || userID != session?.profile.userID || credential != session?.credential {
            let revision = sessionScope.advance()
            var pending = SessionTaskBag()
            artworkLoader.takePending(into: &pending)
            cacheWriter.takePending(into: &pending)
            refreshTask = nil; refreshID = nil; sourceTasks = [:]; sourceTaskIDs = [:]; refreshingSources = []
            quickActionTasks = [:]; similarArtistTasks = [:]; roamingTask = nil; roamingCache = nil
            quickActionStates = [:]; similarArtistStates = [:]; likedPlaylistID = nil; likedSongIDs = []; likedSeedID = nil; likedSongs = [:]; actionSongs = []; referencedSongs = [:]
            detailTasks = [:]; queueArtworkTasks = [:]
            userID = nil; credential = nil; restored = false
            cache = Cache(); recommendations = []; daily = nil; styleDaily = nil; styleCategories = []; isSwitchingStyleTag = false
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
            rebuildSongCatalog()
            recommendations = cache.recommendations
            daily = userID == nil ? nil : cache.snapshots[Self.day(now())]
            let cachedRestoreIDs = Set([hotChart?.numericID, radarPlaylist?.numericID, heroRadarPlaylistID].compactMap { $0 } + memoryPlaylistIDs + rankPlaylistIDs)
            var details: [Int64: NeteasePlaylistDetail] = [:]
            for id in cachedRestoreIDs where cache.details[id] == nil {
                details[id] = try? await pageCache.load(NeteasePlaylistDetail.self, scope: owner, key: "playlist:\(id)")
                guard revision == generation, !Task.isCancelled else { return }
            }
            // A concurrent foreground request may already have installed fresher data.
            var inserted: [Int64] = []
            for (id, detail) in details where cache.details[id] == nil {
                setDetail(detail, id: id)
                inserted.append(id)
            }
            if !inserted.isEmpty {
                rebuildSongCatalog()
                for id in inserted { onDetailChange?(id) }
            }
            restored = true
            onChange?()
            requestDisplayedArtwork()
            requestArtwork(daily?.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL) ?? [])
        }
        if refresh { await self.refresh(force: false) }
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
            async let followed: Void = refreshSource(.followedReleases, credential: credential, revision: revision, force: force)
            async let roaming: Void = refreshRoaming(force: force)
            await feed
            await charts
            if revision == generation, !Task.isCancelled {
                await refreshQuickActionCovers(force: force)
            }
            _ = await (daily, styleDaily, styleConfigs, followed, roaming)
            if revision == generation, refreshID == id {
                refreshTask = nil; refreshID = nil
                if !Task.isCancelled, dailyError == nil, feedError == nil,
                   chartsError == nil, followedReleasesError == nil { lastRefresh = Date() }
            }
        }
        refreshTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func retry(_ source: RetrySource) async {
        guard !Task.isCancelled else { return }
        let revision = generation
        if let refreshTask, !refreshTask.isCancelled {
            await refreshTask.value
            return
        }
        await refreshSource(source, credential: credential, revision: revision, force: true)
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

    private func loadLikedSeed(credential: NeteaseCredential) async throws -> NeteaseMusicSong {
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
            if generation == revision, !Task.isCancelled { newSongsError = error.localizedDescription; onChange?() }
        }
    }

    @ObservationIgnored private var cachedPlaylistCategories: [Int64: NeteaseHomeCategory]?

    func officialPlaylistCategory(id: Int64) -> NeteaseHomeCategory? {
        guard let feed else { return nil }
        if let cachedPlaylistCategories { return cachedPlaylistCategories[id] }
        var categories: [Int64: NeteaseHomeCategory] = [:]
        // First matching block wins, then the first matching hero card.
        for block in feed.blocks.reversed() {
            let category = block.category
            guard category == .radarPlaylists || block.kind == .officialPlaylists else { continue }
            for resource in block.resources where ["list", "playlist"].contains(resource.resourceType ?? "") {
                guard let number = resource.numericID else { continue }
                categories[number] = category
            }
        }
        for hero in feed.heroCards ?? [] where hero.kind == .playlist {
            guard let number = Int64(hero.resourceID), categories[number] == nil else { continue }
            categories[number] = hero.eyebrow.contains("雷达") ? .radarPlaylists : .scenePlaylists
        }
        cachedPlaylistCategories = categories
        return categories[id]
    }

    var hotChartID: Int64? { hotChart?.numericID }

    private var hotChart: NeteaseHomeFeed.Resource? {
        let chartResources = (charts?.resources ?? [])
            + (feed?.blocks.first { $0.category == .charts }?.resources ?? [])
        return chartResources.first {
            ["热歌榜", "云音乐热歌榜", "NeoMusic 热歌榜"].contains($0.title) && ["list", "playlist"].contains($0.resourceType?.lowercased() ?? "")
        }
    }
    private var radarPlaylist: NeteaseHomeFeed.Resource? {
        displayFeedBlocks.first { $0.category == .radarPlaylists }?.resources.first { $0.isDisplayable && ["list", "playlist"].contains($0.resourceType?.lowercased() ?? "") }
    }
    func canOpenCachedQuickAction(_ action: NeteaseHomeQuickAction) -> Bool {
        switch action {
        case .dailySongs: currentDailySnapshot?.songs.isEmpty == false
        case .styleDailySongs: currentStyleDailySnapshot?.songs.isEmpty == false
        case .hotSongs: hotChart?.numericID.flatMap { cachedDetail(id: $0) }?.hasInitialPage == true
        case .privateRadar: radarPlaylist?.numericID.flatMap { cachedDetail(id: $0) }?.hasInitialPage == true
        default: false
        }
    }

    func quickActionArtwork(_ action: NeteaseHomeQuickAction) -> URL? {
        switch action {
        case .dailySongs: currentDailySnapshot?.songs.first?.artworkURL
        case .styleDailySongs: currentStyleDailySnapshot?.songs.first?.artworkURL
        case .hotSongs: hotChart?.numericID.flatMap { chartFirstSongArtworkURL(id: $0) }
        case .heartMode: likedSeedID.flatMap { likedSongs[$0]?.artworkURL }
        case .privateRadar: radarPlaylist?.artworkURL
        case .privateRoaming: roamingCache?.songs.first?.artworkURL
        case .similarSongs: fallbackSimilarSeedSong?.artworkURL
        }
    }

    private var currentDailySnapshot: NeteaseDailySnapshot? {
        guard let daily, daily.date == Self.day(now()) else { return nil }
        return daily
    }

    var currentStyleDailySnapshot: NeteaseStyleDailySnapshot? {
        guard let styleDaily, styleDaily.date == Self.day(now()) else { return nil }
        return styleDaily
    }

    var styleDailyTagLabel: String {
        if let active = currentStyleDailySnapshot?.activeTagLabel, !active.isEmpty {
            return active
        }
        if let card = heroCard(kind: .styleDailySongs) {
            let trimmed = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != "风格推荐", trimmed != "每日推荐" {
                return trimmed
            }
        }
        return ""
    }

    var styleDailyArtistNames: [String] {
        Self.uniqueArtistNames(from: currentStyleDailySnapshot?.songs ?? [])
    }

    var dailyArtistNames: [String] {
        Self.uniqueArtistNames(from: currentDailySnapshot?.songs ?? [])
    }

    var dailyArtistSubtitle: String {
        Self.artistSubtitle(from: currentDailySnapshot?.songs ?? [])
    }

    var hotChartArtistNames: [String] {
        guard let id = hotChart?.numericID, let songs = cache.details[id]?.songs else { return [] }
        return Self.uniqueArtistNames(from: songs)
    }

    var hotChartArtistSubtitle: String {
        guard let id = hotChart?.numericID, let songs = cache.details[id]?.songs else { return "" }
        return Self.artistSubtitle(from: songs)
    }

    func heroCard(kind: NeteaseHomeFeed.HeroCard.Kind) -> NeteaseHomeFeed.HeroCard? {
        heroCards.first(where: { $0.kind == kind })
    }

    var heroHeartPlaylistID: Int64? {
        if let raw = heroCard(kind: .heartMode)?.resourceID, let id = Int64(raw), id > 0 {
            return id
        }
        return likedPlaylistID
    }

    var heroHeartSeedSong: NeteaseMusicSong? {
        guard let song = heroCard(kind: .heartMode)?.seedSong, song.id > 0, !song.unavailable else { return nil }
        return song
    }

    var heroHeartSeedSongID: Int64? {
        if let song = heroHeartSeedSong { return song.id }
        if let id = heroCard(kind: .heartMode)?.seedSongID, id > 0 { return id }
        return nil
    }

    var heroRoamingSeedSongID: Int64? {
        if let card = heroCard(kind: .privateRoaming) {
            if let id = card.seedSongID, id > 0 { return id }
            if let id = Int64(card.resourceID), id > 0 { return id }
        }
        return nil
    }

    var heroRadarPlaylistID: Int64? {
        for card in heroCards where card.kind == .playlist {
            if let id = Int64(card.resourceID), id > 0,
               id == RadarPlaylistTheme.primaryPrivateRadarID || card.eyebrow.contains("雷达") {
                return id
            }
        }
        return radarPlaylist?.numericID
    }

    var memoryPlaylistIDs: [Int64] {
        var ids: [Int64] = []
        var seen = Set<Int64>()
        for block in displayFeedBlocks where block.blockCode == NeteaseMemoryPlaylist.blockCode {
            for resource in block.resources where ["list", "playlist"].contains(resource.resourceType?.lowercased() ?? "") {
                guard let id = resource.numericID, id > 0, seen.insert(id).inserted else { continue }
                ids.append(id)
                if ids.count >= 8 { return ids }
            }
        }
        return ids
    }

    func memoryResource(id: Int64) -> NeteaseHomeFeed.Resource? {
        for block in displayFeedBlocks where block.blockCode == NeteaseMemoryPlaylist.blockCode {
            if let match = block.resources.first(where: { $0.numericID == id }) {
                return match
            }
        }
        return nil
    }

    func memoryArtistNames(playlistID: Int64) -> [String] {
        guard let songs = cache.details[playlistID]?.songs else { return [] }
        return Self.uniqueArtistNames(from: songs, maxSongs: 20, maxNames: 6)
    }

    func radarArtistNames(playlistID: Int64) -> [String] {
        guard let songs = cache.details[playlistID]?.songs else { return [] }
        return Self.uniqueArtistNames(from: songs)
    }

    func radarArtistSubtitle(playlistID: Int64) -> String {
        guard let songs = cache.details[playlistID]?.songs else { return "" }
        return Self.radarArtistSubtitle(from: songs)
    }

    static func uniqueArtistNames(from songs: [NeteaseMusicSong], maxSongs: Int = 35, maxNames: Int = 40) -> [String] {
        var names: [String] = []
        for song in songs.prefix(maxSongs) {
            let credits = (song.artists ?? [])
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let fallback = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            for name in credits.isEmpty ? [fallback] : credits {
                if !name.isEmpty && !names.contains(name) {
                    names.append(name)
                    if names.count == maxNames { return names }
                }
            }
        }
        return names
    }

    static func radarArtistSubtitle(from songs: [NeteaseMusicSong]) -> String {
        uniqueArtistNames(from: songs, maxSongs: 15, maxNames: 7).joined(separator: "、")
    }

    private static func artistSubtitle(from songs: [NeteaseMusicSong]) -> String {
        uniqueArtistNames(from: songs, maxSongs: 15, maxNames: 12).joined(separator: "、")
    }

    var currentDailySnapshotID: String? { currentDailySnapshot?.id }
    var currentDailySongs: [NeteaseMusicSong] { currentDailySnapshot?.songs ?? [] }

    var dailyArtworkExpiresAt: Date? {
        let date = now()
        guard daily?.date == Self.day(date) else { return nil }
        return Self.shanghaiCalendar.dateInterval(of: .day, for: date)?.end
    }

    private func refreshQuickActionCovers(force: Bool) async {
        async let hot: Void = refreshQuickActionPreview(id: hotChart?.numericID, trackLimit: 12, force: force)
        async let radar: Void = refreshQuickActionPreview(id: heroRadarPlaylistID, trackLimit: 18, force: force)
        async let memories: Void = refreshMemoryPlaylistPreviews(force: force)
        async let chartCovers: Void = refreshChartFirstSongCovers(force: force)
        _ = await (hot, radar, memories, chartCovers)
    }

    private func refreshChartFirstSongCovers(force: Bool) async {
        let hotID = hotChart?.numericID
        let ids = Array(rankPlaylistIDs.filter { $0 != hotID }.prefix(10))
        guard !ids.isEmpty else { return }
        let tasks = ids.map { id in
            Task { @MainActor in
                await self.refreshQuickActionPreview(id: id, trackLimit: 1, force: force)
            }
        }
        await withTaskCancellationHandler {
            for task in tasks {
                await task.value
            }
        } onCancel: {
            for task in tasks {
                task.cancel()
            }
        }
    }

    private func refreshMemoryPlaylistPreviews(force: Bool) async {
        let ids = memoryPlaylistIDs
        guard !ids.isEmpty else { return }
        let tasks = ids.map { id in
            Task { @MainActor in
                await self.refreshQuickActionPreview(id: id, trackLimit: 12, force: force)
            }
        }
        await withTaskCancellationHandler {
            for task in tasks {
                await task.value
            }
        } onCancel: {
            for task in tasks {
                task.cancel()
            }
        }
    }

    private func refreshQuickActionPreview(id: Int64?, trackLimit: Int, force: Bool) async {
        guard let id else { return }
        let revision = generation, credential = credential
        do {
            _ = try await restoreCachedDetail(id: id)
            if try await joinDetail(id) == nil {
                let cached = cache.details[id]
                let hasEnoughTracks = cached.map { $0.nextOffset >= min(trackLimit, $0.orderedTrackIDs.count) } ?? false
                if !force, hasEnoughTracks, let date = refreshedDetails[id], Date().timeIntervalSince(date) < 300 { return }
                let previous = cache.details[id]
                _ = try await fetchDetail(id: id, refresh: true, preloadArtwork: false) { [client] in
                    let preview = try await client.detail(id: id, credential: credential, trackLimit: trackLimit)
                    guard let previous, previous.orderedTrackIDs == preview.orderedTrackIDs, previous.nextOffset > preview.nextOffset else { return preview }
                    let replacement = Dictionary(preview.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    return NeteasePlaylistDetail(playlist: preview.playlist,
                        songs: previous.songs.map { replacement[$0.id] ?? $0 }, addedTimes: preview.addedTimes,
                        trackIDs: preview.orderedTrackIDs, loadedTrackCount: previous.nextOffset)
                }
            }
            try Task.checkCancellation()
            guard revision == generation else { return }
            onChange?()
            requestDisplayedArtwork()
        } catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
        }
    }

    private func refreshRoaming(force: Bool) async {
        guard credential != nil else { return }
        if !force, let roamingCache, Date().timeIntervalSince(roamingCache.date) < 300 { return }
        _ = try? await prepareRoaming(refresh: true)
    }

    private func prepareRoaming(refresh: Bool = false) async throws -> RoamingCache {
        try Task.checkCancellation()
        if let roamingTask {
            let value = try await roamingTask.value
            try Task.checkCancellation()
            return value
        }
        if !refresh, let roamingCache, !roamingCache.consumed { return roamingCache }
        guard let credential else { throw NeteaseHomeActionError.loginRequired }
        let revision = generation
        let task: Task<RoamingCache, Error> = sessionScope.throwingTask { [self] in
            defer { if generation == revision { roamingTask = nil } }
            do {
                let songs = try await client.personalFM(credential: credential, mode: "EXPLORE", limit: 30)
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                var seen = Set<Int64>()
                let valid = songs.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
                guard !valid.isEmpty else { throw NeteaseHomeActionError.emptySongs }
                let value = RoamingCache(id: UUID(), songs: valid, date: Date())
                roamingCache = value
                save(value, key: "home-roaming")
                rebuildSongCatalog()
                onChange?()
                requestDisplayedArtwork()
                return value
            } catch {
                sessionScope.report(error, revision: revision, signedIn: true)
                throw error
            }
        }
        roamingTask = task
        let value = try await task.value
        try Task.checkCancellation()
        return value
    }

    var canRequestHeartRecommendations: Bool {
        userID != nil && credential != nil && (likedPlaylistID ?? 0) > 0
    }

    func heartRecommendations(seedID: Int64) async throws -> [NeteaseMusicSong] {
        guard let credential, let playlistID = likedPlaylistID, playlistID > 0, seedID > 0 else {
            throw NeteaseHomeActionError.noFavoritePlaylist
        }
        let songs = try await continuationBatch { [client] in
            try await client.intelligenceModeSongs(playlistID: playlistID, seedSongID: seedID, credential: credential)
        }
        guard likedPlaylistID == playlistID else { throw CancellationError() }
        actionSongs = songs
        rebuildSongCatalog()
        return songs
    }

    func nextRoamingSongs() async throws -> [NeteaseMusicSong] {
        guard restored, let credential else { throw NeteaseHomeActionError.loginRequired }
        return try await continuationBatch { [client] in
            try await client.personalFM(credential: credential, mode: "EXPLORE", limit: 30)
        }
    }

    private func continuationBatch(_ fetch: @escaping @Sendable () async throws -> [NeteaseMusicSong]) async throws -> [NeteaseMusicSong] {
        try Task.checkCancellation()
        let revision = generation
        let task = sessionScope.throwingTask { try await fetch() }
        let songs: [NeteaseMusicSong]
        do {
            songs = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            throw error
        }
        try Task.checkCancellation()
        guard generation == revision else { throw CancellationError() }
        var seen = Set<Int64>()
        return songs.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
    }

    @discardableResult
    func retainReferencedSongs(ids: Set<Int64>, adding songs: [NeteaseMusicSong] = []) -> Bool {
        guard userID != nil else { return false }
        var retained = Dictionary(songCatalog.filter { ids.contains($0.id) }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        for song in songs where ids.contains(song.id) { retained[song.id] = song }
        guard referencedSongs != retained else { return false }
        referencedSongs = retained
        rebuildSongCatalog()
        return true
    }

    func consumeRoamingBatch(id: UUID) {
        guard var value = roamingCache, value.id == id, !value.consumed else { return }
        value.consumed = true
        roamingCache = value
        save(value, key: "home-roaming")
    }
    func performQuickAction(_ action: NeteaseHomeQuickAction, currentSongID: Int64? = nil,
                            prependSeedIfNotPlaying: Bool = false) async throws -> NeteaseHomeQuickActionResult {
        try Task.checkCancellation()
        let revision = generation, credential = credential
        while let pending = quickActionTasks[action] {
            let result = await pending.result
            guard sessionScope.isCurrent(revision) else { throw CancellationError() }
            if case .failure = result, pending.isCancelled { continue }
            return try result.get()
        }
        quickActionStates[action] = .loading; onChange?()
        let task: Task<NeteaseHomeQuickActionResult, Error> = sessionScope.throwingTask { [self] in
            defer { if generation == revision { quickActionTasks[action] = nil } }
            do {
                if action != .hotSongs, credential == nil { throw NeteaseHomeActionError.loginRequired }
                let result: NeteaseHomeQuickActionResult
                switch action {
                case .dailySongs:
                    if currentDailySnapshot?.songs.isEmpty != false {
                        await refreshDaily(credential: credential, revision: revision)
                    }
                    try Task.checkCancellation()
                    guard let daily = currentDailySnapshot, !daily.songs.isEmpty else {
                        if let dailyError { throw NeteaseHomeActionError.requestFailed(dailyError) }
                        throw NeteaseHomeActionError.emptySongs
                    }
                    result = .daily(daily)
                case .styleDailySongs:
                    if currentStyleDailySnapshot?.songs.isEmpty != false {
                        await refreshStyleDaily(credential: credential, revision: revision)
                    }
                    try Task.checkCancellation()
                    guard let styleSnapshot = currentStyleDailySnapshot, !styleSnapshot.songs.isEmpty else {
                        if let styleDailyError { throw NeteaseHomeActionError.requestFailed(styleDailyError) }
                        throw NeteaseHomeActionError.emptySongs
                    }
                    result = .styleDaily(styleSnapshot)
                case .hotSongs:
                    if hotChart == nil {
                        let value = try await client.homeCharts(credential: credential)
                        try Task.checkCancellation()
                        guard generation == revision else { throw CancellationError() }
                        charts = value; chartsError = nil; save(value, key: "home-charts")
                    }
                    guard let resource = hotChart else { throw NeteaseHomeActionError.noHotChart }
                    result = .playlist(Self.playlist(resource))
                case .privateRadar:
                    if radarPlaylist == nil { await refresh(force: true) }
                    try Task.checkCancellation()
                    guard let resource = radarPlaylist else {
                        if let feedError { throw NeteaseHomeActionError.requestFailed(feedError) }
                        throw NeteaseHomeActionError.noRadar
                    }
                    result = .playlist(Self.playlist(resource))
                case .heartMode:
                    guard let playlistID = heroHeartPlaylistID, playlistID > 0 else { throw NeteaseHomeActionError.noFavoritePlaylist }
                    let seed: NeteaseMusicSong
                    if let embedded = heroHeartSeedSong {
                        seed = embedded
                    } else if let cardSeedID = heroHeartSeedSongID,
                              let cached = likedSongs[cardSeedID]
                                ?? referencedSongs[cardSeedID]
                                ?? songCatalog.first(where: { $0.id == cardSeedID && !$0.unavailable }),
                              !cached.unavailable {
                        seed = cached
                    } else if let cardSeedID = heroHeartSeedSongID,
                              let fetched = try? await client.songs(ids: [cardSeedID], credential: credential!).first(where: { $0.id == cardSeedID && !$0.unavailable }) {
                        seed = fetched
                    } else {
                        seed = try await loadLikedSeed(credential: credential!)
                    }
                    try Task.checkCancellation()
                    guard generation == revision else { throw CancellationError() }
                    likedSeedID = seed.id; likedSongs[seed.id] = seed; referencedSongs[seed.id] = seed
                    let intelligence = try await client.intelligenceModeSongs(playlistID: playlistID, seedSongID: seed.id, credential: credential!)
                    result = .songs([seed] + intelligence)
                case .privateRoaming:
                    let batch = try await prepareRoaming()
                    result = .roaming(id: batch.id, songs: batch.songs)
                case .similarSongs:
                    var resolvedSeedID = (currentSongID ?? 0) > 0 ? currentSongID : fallbackSimilarSeedSong?.id
                    if resolvedSeedID == nil, let credential, !likedSongIDs.isEmpty, (likedPlaylistID ?? 0) > 0 {
                        if let loadedSeed = try? await loadLikedSeed(credential: credential) {
                            likedSeedID = loadedSeed.id
                            likedSongs[loadedSeed.id] = loadedSeed
                            resolvedSeedID = loadedSeed.id
                        }
                    }
                    guard let seedID = resolvedSeedID, seedID > 0 else { throw NeteaseHomeActionError.noCurrentOnlineSong }
                    let similar = try await client.similarSongs(id: seedID, credential: credential)
                    guard !similar.isEmpty else { throw NeteaseHomeActionError.emptySongs }
                    if prependSeedIfNotPlaying,
                       let seedModel = likedSongs[seedID] ?? songCatalog.first(where: { $0.id == seedID && !$0.unavailable }),
                       !seedModel.unavailable {
                        result = .songs([seedModel] + similar)
                    } else {
                        result = .songs(similar)
                    }
                }
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                let playable: NeteaseHomeQuickActionResult
                if case let .songs(songs) = result {
                    var seen = Set<Int64>()
                    let valid = songs.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
                    guard !valid.isEmpty else { throw NeteaseHomeActionError.emptySongs }
                    actionSongs = valid; rebuildSongCatalog(); playable = .songs(valid)
                } else { playable = result }
                quickActionStates[action] = nil; onChange?()
                return playable
            } catch {
                sessionScope.report(error, revision: revision, signedIn: credential != nil)
                if generation == revision {
                    quickActionStates[action] = Task.isCancelled || error is CancellationError ? nil : .failed(error.localizedDescription)
                    onChange?()
                }
                throw error
            }
        }
        quickActionTasks[action] = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        return try result.get()
    }

    func performSimilarArtistStation(cardID: String, artistIDs: [Int64]) async throws -> [NeteaseMusicSong] {
        try Task.checkCancellation()
        let revision = generation, credential = credential
        while let existing = similarArtistTasks[cardID] {
            let result = await existing.result
            guard sessionScope.isCurrent(revision) else { throw CancellationError() }
            if case .failure = result, existing.isCancelled { continue }
            return try result.get()
        }
        similarArtistStates[cardID] = .loading
        onChange?()
        let task: Task<[NeteaseMusicSong], Error> = sessionScope.throwingTask { [self] in
            defer { if generation == revision { similarArtistTasks[cardID] = nil } }
            do {
                let songs: [NeteaseMusicSong]
                if let credential {
                    let roaming = try await client.similarRoamingFM(
                        sourceType: .artist,
                        sourceIDs: artistIDs,
                        credential: credential,
                        limit: 9
                    )
                    if !roaming.isEmpty {
                        songs = roaming
                    } else {
                        songs = try await client.similarArtistStationSongs(artistIDs: artistIDs, credential: credential)
                    }
                } else {
                    songs = try await client.similarArtistStationSongs(artistIDs: artistIDs, credential: nil)
                }
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                var seen = Set<Int64>()
                let valid = songs.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
                guard !valid.isEmpty else { throw NeteaseHomeActionError.emptySongs }
                actionSongs = valid
                rebuildSongCatalog()
                similarArtistStates[cardID] = nil
                onChange?()
                return valid
            } catch {
                sessionScope.report(error, revision: revision, signedIn: credential != nil)
                if generation == revision {
                    similarArtistStates[cardID] = Task.isCancelled || error is CancellationError ? nil : .failed(error.localizedDescription)
                    onChange?()
                }
                throw error
            }
        }
        similarArtistTasks[cardID] = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        return try result.get()
    }

    func performSimilarSongStation(cardID: String, songIDs: [Int64]) async throws -> [NeteaseMusicSong] {
        try Task.checkCancellation()
        let revision = generation, credential = credential
        while let existing = similarArtistTasks[cardID] {
            let result = await existing.result
            guard sessionScope.isCurrent(revision) else { throw CancellationError() }
            if case .failure = result, existing.isCancelled { continue }
            return try result.get()
        }
        similarArtistStates[cardID] = .loading
        onChange?()
        let task: Task<[NeteaseMusicSong], Error> = sessionScope.throwingTask { [self] in
            defer { if generation == revision { similarArtistTasks[cardID] = nil } }
            do {
                let firstSeedID = songIDs.first
                let cachedSeed: NeteaseMusicSong? = firstSeedID.flatMap { id in
                    if let song = referencedSongs[id] ?? likedSongs[id] ?? songCatalog.first(where: { $0.id == id }), !song.unavailable {
                        return song
                    }
                    return nil
                }
                async let fetchedSeedTask: NeteaseMusicSong? = {
                    if let cachedSeed { return cachedSeed }
                    guard let firstSeedID, firstSeedID > 0 else { return nil }
                    return try? await client.songs(ids: [firstSeedID], credential: credential).first(where: { $0.id == firstSeedID && !$0.unavailable })
                }()

                let roamingSongs: [NeteaseMusicSong]
                if let credential {
                    let roaming = try await client.similarRoamingFM(
                        sourceType: .song,
                        sourceIDs: songIDs,
                        credential: credential,
                        limit: 9
                    )
                    if !roaming.isEmpty {
                        roamingSongs = roaming
                    } else if let firstID = firstSeedID {
                        roamingSongs = try await client.similarSongs(id: firstID, credential: credential)
                    } else {
                        roamingSongs = []
                    }
                } else if let firstID = firstSeedID {
                    roamingSongs = try await client.similarSongs(id: firstID, credential: nil)
                } else {
                    roamingSongs = []
                }

                let seedSong = await fetchedSeedTask
                let songs: [NeteaseMusicSong] = if let seedSong, seedSong.id > 0, !seedSong.unavailable {
                    [seedSong] + roamingSongs
                } else {
                    roamingSongs
                }
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                var seen = Set<Int64>()
                let valid = songs.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
                guard !valid.isEmpty else { throw NeteaseHomeActionError.emptySongs }
                actionSongs = valid
                rebuildSongCatalog()
                similarArtistStates[cardID] = nil
                onChange?()
                return valid
            } catch {
                sessionScope.report(error, revision: revision, signedIn: credential != nil)
                if generation == revision {
                    similarArtistStates[cardID] = Task.isCancelled || error is CancellationError ? nil : .failed(error.localizedDescription)
                    onChange?()
                }
                throw error
            }
        }
        similarArtistTasks[cardID] = task
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        return try result.get()
    }

    func nextSimilarRoamingSongs(
        sourceType: NeteaseSimilarRoamingSourceType,
        sourceIDs: [Int64]
    ) async throws -> [NeteaseMusicSong] {
        guard let credential else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        do {
            let fetched = try await client.similarRoamingFM(
                sourceType: sourceType,
                sourceIDs: sourceIDs,
                credential: credential,
                limit: 9
            )
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            var seen = Set<Int64>()
            let valid = fetched.filter { $0.id > 0 && !$0.unavailable && seen.insert($0.id).inserted }
            if !valid.isEmpty {
                for song in valid { referencedSongs[song.id] = song }
                rebuildSongCatalog()
            }
            return valid
        } catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            throw error
        }
    }
    private static func playlist(_ resource: NeteaseHomeFeed.Resource) -> NeteaseMusicPlaylist {
        .init(id: resource.numericID!, title: resource.title, creator: resource.uiElement?.subTitle?.title ?? "",
              creatorID: 0, artworkURL: resource.artworkURL, trackCount: 0, isFavorites: false)
    }

    private func refreshCharts(credential: NeteaseCredential?, revision: UUID) async {
        do {
            let value = try await client.homeCharts(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            charts = value; chartsError = nil; save(value, key: "home-charts"); onChange?(); requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if generation == revision, !Task.isCancelled { chartsError = error.localizedDescription; onChange?() }
        }
    }
    private func refreshFollowed(credential: NeteaseCredential?, revision: UUID) async {
        guard let credential else { return }
        do {
            let value = try await client.followedArtistReleases(credential: credential, cached: followedReleases,
                onAuthenticationRequired: sessionScope.authenticationHandler(signedIn: true))
            try Task.checkCancellation()
            guard generation == revision else { return }
            followedReleases = value; followedReleasesError = nil; save(value, key: "home-followed"); onChange?(); requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if generation == revision, !Task.isCancelled {
                followedReleasesError = error.localizedDescription; onChange?()
            }
        }
    }

    private func refreshFeed(credential: NeteaseCredential?, revision: UUID, force: Bool) async {
        do {
            let shouldShuffle = force && feed?.heroCards != nil
            let value = try await client.homeRecommendFeed(credential: credential, refresh: shouldShuffle)
            try Task.checkCancellation()
            guard generation == revision else { return }
            save(value, key: "feed")
            publishFeed(value)
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if generation == revision, !Task.isCancelled { feedError = error.localizedDescription; onChange?() }
        }
    }

    private func publishFeed(_ value: NeteaseHomeFeed) {
        feed = value; feedError = nil
        rebuildSongCatalog()
        onChange?()
        requestDisplayedArtwork()
    }

    private func refreshRecommendations(credential: NeteaseCredential?, revision: UUID) async {
        guard !(feed?.blocks.contains { $0.category == .recommendedPlaylists && $0.hasDisplayableResources } ?? false) else {
            recommendationsError = nil
            return
        }
        do {
            try Task.checkCancellation()
            let items = try await client.homeRecommendations(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            recommendations = items; cache.recommendations = items; recommendationsError = nil; save(items, key: "recommendations")
            PerformanceDiagnostics.event("NetworkContentReady"); onChange?()
            requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if generation == revision, !Task.isCancelled { recommendationsError = error.localizedDescription; onChange?() }
        }
    }
    private func refreshDaily(credential: NeteaseCredential?, revision: UUID) async {
        guard let credential else { return }
        do {
            try Task.checkCancellation()
            let date = Self.day(now())
            let songs = try await client.dailyRecommendations(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            let previous = cache.snapshots[date]
            let snapshot = NeteaseDailySnapshot(date: date, songs: songs, id: previous?.songs.map(\.id) == songs.map(\.id) ? previous!.id : UUID().uuidString)
            try await Self.writeDailyArchive(snapshot, root: dailyHistoryDirectory, scope: scope)
            try Task.checkCancellation()
            guard generation == revision else { return }
            cache.snapshots[snapshot.id] = snapshot
            daily = snapshot; cache.snapshots[date] = snapshot; dailyError = nil
            rebuildSongCatalog()
            save(snapshot, key: "daily:" + snapshot.id)
            save(snapshot, key: "daily:" + date)
            PerformanceDiagnostics.event("NetworkContentReady"); onChange?()
            requestDisplayedArtwork()
            requestArtwork(songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL))
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if generation == revision, !Task.isCancelled { dailyError = error.localizedDescription; onChange?() }
        }
    }
    private func refreshStyleDaily(credential: NeteaseCredential?, revision: UUID) async {
        guard let credential else { return }
        do {
            try Task.checkCancellation()
            let date = Self.day(now())
            let fetched = try await client.styleDailyRecommendations(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            let previous = styleDaily
            let sameContent = previous?.date == date
                && previous?.songs.map(\.id) == fetched.songs.map(\.id)
                && previous?.activeTags == fetched.tags
            let snapshot = NeteaseStyleDailySnapshot(
                date: date,
                activeTags: fetched.tags,
                songs: fetched.songs,
                id: sameContent ? previous!.id : UUID().uuidString
            )
            styleDaily = snapshot
            styleDailyError = nil
            rebuildSongCatalog()
            save(snapshot, key: "style-daily:" + date)
            onChange?()
            requestDisplayedArtwork()
            requestArtwork(fetched.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL))
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if generation == revision, !Task.isCancelled {
                styleDailyError = error.localizedDescription
                onChange?()
            }
        }
    }

    private func refreshStyleCategoriesIfNeeded(credential: NeteaseCredential?, revision: UUID, force: Bool) async {
        guard let credential else { return }
        if !force, !styleCategories.isEmpty { return }
        do {
            try Task.checkCancellation()
            let categories = try await client.styleDailyConfigs(credential: credential)
            try Task.checkCancellation()
            guard generation == revision, !categories.isEmpty else { return }
            styleCategories = categories
            save(categories, key: "style-categories")
            onChange?()
        } catch {}
    }

    func ensureStyleCategoriesLoaded() async {
        guard styleCategories.isEmpty, let credential else { return }
        await refreshStyleCategoriesIfNeeded(credential: credential, revision: generation, force: true)
    }

    func loadStyleDailySnapshot(force: Bool = false) async throws -> NeteaseStyleDailySnapshot {
        guard let credential else { throw NeteaseHomeActionError.loginRequired }
        let revision = generation
        if styleCategories.isEmpty {
            Task { @MainActor [weak self] in
                await self?.ensureStyleCategoriesLoaded()
            }
        }
        if !force, let current = currentStyleDailySnapshot, !current.songs.isEmpty {
            return current
        }
        await refreshStyleDaily(credential: credential, revision: revision)
        try Task.checkCancellation()
        guard generation == revision else { throw CancellationError() }
        if let current = currentStyleDailySnapshot, !current.songs.isEmpty {
            return current
        }
        if let styleDailyError {
            throw NeteaseHomeActionError.requestFailed(styleDailyError)
        }
        throw NeteaseHomeActionError.emptySongs
    }

    func selectStyleDailyTag(_ tag: NeteaseStyleTag) async throws -> NeteaseStyleDailySnapshot {
        guard let credential else { throw NeteaseHomeActionError.loginRequired }
        let revision = generation
        isSwitchingStyleTag = true
        onChange?()
        defer {
            if generation == revision {
                isSwitchingStyleTag = false
                onChange?()
            }
        }
        do {
            try await client.saveStyleDailyTag(categoryID: tag.categoryID, tagIDs: [tag.tagID], credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            let fetched = try await client.styleDailyRecommendations(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            let date = Self.day(now())
            let resolvedTags = fetched.tags.isEmpty ? [tag] : fetched.tags
            let snapshot = NeteaseStyleDailySnapshot(
                date: date,
                activeTags: resolvedTags,
                songs: fetched.songs
            )
            styleDaily = snapshot
            styleDailyError = nil
            rebuildSongCatalog()
            save(snapshot, key: "style-daily:" + date)
            onChange?()
            requestArtwork(fetched.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL))
            return snapshot
        } catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            throw error
        }
    }

    var cachedSongs: [NeteaseMusicSong] { userID == nil ? [] : songCatalog }
    func restoreCachedSongs(ids: Set<Int64>) async -> [NeteaseMusicSong] {
        guard userID != nil, !ids.isEmpty, !Task.isCancelled else { return [] }
        let revision = generation, owner = scope
        let loaded = cachedSongs.filter { ids.contains($0.id) }
        let missing = ids.subtracting(loaded.map(\.id))
        guard !missing.isEmpty else { return loaded }
        let recovered = (try? await Self.readCachedSongs(ids: missing, scope: owner, dailyHistoryDirectory: dailyHistoryDirectory,
                                                       pageCache: pageCache)) ?? []
        guard revision == generation, !Task.isCancelled else { return [] }
        return loaded + recovered
    }

    private struct CachedSongLookup: Sendable {
        var remaining: Set<Int64>
        var songs: [NeteaseMusicSong] = []

        mutating func appendMatches(from songs: [NeteaseMusicSong]) {
            for song in songs where remaining.remove(song.id) != nil {
                self.songs.append(song)
                if remaining.isEmpty { break }
            }
        }
    }

    @concurrent private static func readCachedSongs(ids: Set<Int64>, scope: String, dailyHistoryDirectory: URL,
                                                   pageCache: NeteasePageCache) async throws -> [NeteaseMusicSong] {
        var lookup = CachedSongLookup(remaining: ids)
        lookup = (try? await pageCache.reduceEntries(NeteasePlaylistDetail.self, scope: scope, prefix: "playlist:",
                                                     into: lookup) { lookup, _, detail in
            lookup.appendMatches(from: detail.songs)
            return !lookup.remaining.isEmpty
        }) ?? lookup
        if lookup.remaining.isEmpty { return lookup.songs }
        lookup = (try? await pageCache.reduceEntries(NeteaseDailySnapshot.self, scope: scope, prefix: "daily:",
                                                     into: lookup) { lookup, key, snapshot in
            if matches(snapshot, key: String(key.dropFirst("daily:".count))) {
                lookup.appendMatches(from: snapshot.songs)
            }
            return !lookup.remaining.isEmpty
        }) ?? lookup
        if lookup.remaining.isEmpty { return lookup.songs }
        try Task.checkCancellation()
        let history = dailyHistoryDirectory.appendingPathComponent(scope, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        for file in files where file.pathExtension == "json" {
            try Task.checkCancellation()
            let key = file.deletingPathExtension().lastPathComponent
            if let snapshot = try? readDailyArchive(key: key, root: dailyHistoryDirectory, scope: scope) {
                lookup.appendMatches(from: snapshot.songs)
            }
            if lookup.remaining.isEmpty { break }
        }
        return lookup.songs
    }
    private func rebuildSongCatalog() {
        let songs = cache.details.values.flatMap(\.songs) + cache.snapshots.values.flatMap(\.songs)
            + (styleDaily?.songs ?? [])
            + displayFeedBlocks.flatMap { $0.resources.compactMap(\.song) }
            + heroCards.compactMap(\.seedSong)
            + actionSongs + (roamingCache?.songs ?? [])
            + Array(referencedSongs.values)
        songCatalog = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values.sorted { $0.id < $1.id }
    }
    func dailySnapshot(id: String) -> NeteaseDailySnapshot? { cache.snapshots[id] }
    func dailySnapshot(date: String) -> NeteaseDailySnapshot? { cache.snapshots[date] }
    func cachedDetail(id: Int64) -> NeteasePlaylistDetail? { cache.details[id] }
    nonisolated private static func matches(_ snapshot: NeteaseDailySnapshot, key: String) -> Bool {
        DailySnapshotKey.isValid(snapshot.id) && DailySnapshotKey.isDate(snapshot.date)
            && (snapshot.id == key || snapshot.date == key)
            && (UUID(uuidString: snapshot.id) != nil || snapshot.id == snapshot.date)
    }

    nonisolated private static func dailyArchiveURL(key: String, root: URL, scope: String) -> URL? {
        guard DailySnapshotKey.isValid(key), let owner = Int64(scope), owner > 0, scope == String(owner) else { return nil }
        let directory = root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(scope, isDirectory: true)
        let file = directory.appendingPathComponent(key).appendingPathExtension("json")
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.path,
              file.resolvingSymlinksInPath().standardizedFileURL.path == file.path else { return nil }
        return file
    }

    nonisolated private static func readDailyArchive(key: String, root: URL, scope: String) throws -> NeteaseDailySnapshot? {
        guard let file = dailyArchiveURL(key: key, root: root, scope: scope),
              let snapshot = try AtomicJSONStore.read(NeteaseDailySnapshot.self, from: file),
              matches(snapshot, key: key) else { return nil }
        return snapshot
    }

    @concurrent private static func writeDailyArchive(_ snapshot: NeteaseDailySnapshot, root: URL, scope: String) async throws {
        guard let file = dailyArchiveURL(key: snapshot.id, root: root, scope: String(scope)) else { throw CocoaError(.fileWriteInvalidFileName) }
        try AtomicJSONStore.write(snapshot, to: file)
    }

    @concurrent private static func loadDailyArchive(key: String, root: URL, scope: String) async throws -> NeteaseDailySnapshot? {
        try readDailyArchive(key: key, root: root, scope: scope)
    }

    func loadDailySnapshot(id: String) async throws -> NeteaseDailySnapshot? {
        try Task.checkCancellation()
        guard userID != nil, DailySnapshotKey.isValid(id) else { return nil }
        if let cached = cache.snapshots[id] { return cached }
        let revision = generation, owner = scope
        var snapshot = try? await pageCache.load(NeteaseDailySnapshot.self, scope: owner, key: "daily:" + id)
        if snapshot.map({ Self.matches($0, key: id) }) != true {
            snapshot = try? await Self.loadDailyArchive(key: id, root: dailyHistoryDirectory, scope: owner)
        }
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        if let cached = cache.snapshots[id] { return cached }
        guard let snapshot else { return nil }
        cache.snapshots[id] = snapshot
        cache.snapshots[snapshot.id] = snapshot
        rebuildSongCatalog()
        save(snapshot, key: "daily:" + id)
        onChange?()
        return snapshot
    }

    func restoreCachedDetail(id: Int64, publish: Bool = true) async throws -> NeteasePlaylistDetail? {
        try Task.checkCancellation()
        if let cached = cache.details[id] { return cached }
        let revision = generation, owner = scope
        let detail = try? await pageCache.load(NeteasePlaylistDetail.self, scope: owner, key: "playlist:\(id)")
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        if let cached = cache.details[id] { return cached }
        guard let detail else { return nil }
        setDetail(detail, id: id)
        rebuildSongCatalog()
        if publish { onDetailChange?(id) }
        return detail
    }

    func cachedPlaylistCoverFile(id: Int64, owner: Int64) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let isChart = isChartPlaylist(id: id)
        let detail = try? await pageCache.load(NeteasePlaylistDetail.self, scope: String(owner), key: "playlist:\(id)")
        guard let remote = detail?.displayArtworkURL(ownerID: owner, isChart: isChart), !Task.isCancelled else { return nil }
        return await artworkCache.cachedFileURL(for: remote, scope: String(owner))
    }

    func playlistArtworkFile(id: Int64) async throws -> URL? {
        let revision = generation
        _ = try await restoreCachedDetail(id: id, publish: false)
        _ = try await joinDetail(id)
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        let detail: NeteasePlaylistDetail
        if let cached = cache.details[id], cached.orderedTrackIDs.isEmpty || cached.nextOffset > 0 { detail = cached }
        else {
            let credential = credential
            detail = try await fetchDetail(id: id, preloadArtwork: false, publish: false) { [client] in
                try await client.detail(id: id, credential: credential, trackLimit: 1)
            }
        }
        try Task.checkCancellation()
        let isChart = isChartPlaylist(id: id, playlist: detail.playlist)
        guard generation == revision, let remote = detail.displayArtworkURL(ownerID: userID, isChart: isChart) else { return nil }
        let owner = scope
        let task = sessionScope.throwingTask { [artworkCache] in
            try await artworkCache.imageURL(for: remote, scope: owner)
        }
        let file = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        return file
    }

    func detail(id: Int64, force: Bool = false) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        let revision = generation
        _ = try await restoreCachedDetail(id: id)
        let joined = try await joinDetail(id)
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        if let cached = cache.details[id], joined != nil || (!force && refreshedDetails[id].map { Date().timeIntervalSince($0) < 300 } == true) {
            if cached.hasInitialPage { return cached }
            let credential = credential
            return try await fetchDetail(id: id, refresh: true) { [client] in
                try await client.loadMore(cached, credential: credential, limit: cached.initialPageCount - cached.nextOffset)
            }
        }
        let limit = max(NeteasePlaylistDetail.initialPageSize, cache.details[id]?.nextOffset ?? 0)
        let credential = credential
        return try await fetchDetail(id: id, refresh: true) { [client] in
            try await client.detail(id: id, credential: credential, trackLimit: limit)
        }
    }

    func loadMoreDetail(id: Int64) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        let revision = generation
        _ = try await restoreCachedDetail(id: id)
        let previousOffset = cache.details[id]?.nextOffset ?? 0
        let joined = try await joinDetail(id)
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        if let joined, joined.isComplete || joined.nextOffset > previousOffset { return joined }
        guard let cached = cache.details[id] else { return try await detail(id: id) }
        guard !cached.isComplete else { return cached }
        let credential = credential
        return try await fetchDetail(id: id) { [client] in
            try await client.loadMore(cached, credential: credential)
        }
    }

    func completeDetail(id: Int64) async throws -> NeteasePlaylistDetail {
        try Task.checkCancellation()
        let revision = generation
        _ = try await restoreCachedDetail(id: id)
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        if let cached = cache.details[id], cached.isComplete { return cached }
        _ = try await joinDetail(id)
        guard sessionScope.isCurrent(revision) else { throw CancellationError() }
        let detail: NeteasePlaylistDetail
        if let cached = cache.details[id] { detail = cached }
        else { detail = try await self.detail(id: id) }
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        if detail.isComplete { return detail }
        let credential = credential
        if detailTasks[id] != nil {
            _ = try await joinDetail(id)
            guard sessionScope.isCurrent(revision) else { throw CancellationError() }
            return try await completeDetail(id: id)
        }
        return try await fetchDetail(id: id) { [client] in
            try await client.complete(detail, credential: credential)
        }
    }

    private func joinDetail(_ id: Int64) async throws -> NeteasePlaylistDetail? {
        guard let task = detailTasks[id] else { return nil }
        let revision = generation
        do { return try await existing(task) }
        catch is CancellationError {
            try Task.checkCancellation()
            guard revision == generation else { throw CancellationError() }
            return nil
        }
    }

    private func existing(_ task: Task<NeteasePlaylistDetail, Error>) async throws -> NeteasePlaylistDetail {
        let revision = generation
        let value = try await task.value
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        return value
    }

    private func fetchDetail(id: Int64, refresh: Bool = false, preloadArtwork: Bool = true, publish: Bool = true,
                             operation: @escaping @MainActor () async throws -> NeteasePlaylistDetail) async throws -> NeteasePlaylistDetail {
        let revision = generation
        let task = sessionScope.throwingTask { [self] in
            defer { if generation == revision { detailTasks[id] = nil } }
            let value: NeteasePlaylistDetail
            do { value = try await operation() }
            catch {
                sessionScope.report(error, revision: revision, signedIn: credential != nil)
                try Task.checkCancellation()
                guard generation == revision else { throw CancellationError() }
                throw error
            }
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            setDetail(value, id: id)
            if refresh { refreshedDetails[id] = Date() }
            rebuildSongCatalog()
            save(value, key: "playlist:\(id)")
            if publish { onDetailChange?(id) }
            if preloadArtwork { requestArtwork([value.playlist.artworkURL].compactMap { $0 } + value.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL)) }
            return value
        }
        detailTasks[id] = task
        return try await existing(task)
    }
    func cachedArtworkURL(remote: URL) -> URL? { artworkLoader.cachedURL(remote) }
    func cachedArtworkFile(_ remote: URL) async -> URL? { await artworkLoader.cachedFile(remote) }
    private func requestDisplayedArtwork() {
        let heroURLs = heroCards.compactMap(\.artworkURL)
            + heroCards.flatMap { ($0.artists ?? []).compactMap(\.artworkURL) }
            + heroReleaseCandidates.compactMap(\.resource.artworkURL)
            + heroFeaturedPlaylists.compactMap(\.artworkURL)
            + [fallbackSimilarSeedSong?.artworkURL].compactMap { $0 }
        let urls = heroURLs
            + displayFeedBlocks.flatMap { $0.resources.compactMap(\.artworkURL) }
            + NeteaseHomeQuickAction.allCases.compactMap { quickActionArtwork($0) }
        requestArtwork(urls)
    }

    func requestArtwork(_ urls: [URL]) { artworkLoader.request(urls) }

    var canRequestQueueArtwork: Bool { restored && userID != nil }

    func requestQueueArtwork(_ remote: URL, foreground: Bool,
                             after pending: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard canRequestQueueArtwork, remote.scheme == "https", !Task.isCancelled else {
            pending?.cancel()
            return nil
        }
        if pending == nil, cachedArtworkURL(remote: remote) != nil {
            onArtworkChange?([remote])
            return nil
        }
        let revision = generation, owner = scope, id = UUID()
        let task = sessionScope.task { [self] in
            defer { queueArtworkTasks[id] = nil }
            if let pending {
                await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
                guard !Task.isCancelled, generation == revision, cachedArtworkURL(remote: remote) == nil else { return }
            }
            await artworkLoader.load(remote, owner: owner, revision: revision, demand: foreground ? .foreground : .prefetch)
        }
        queueArtworkTasks[id] = task
        return task
    }

    func flush() async { await cacheWriter.flush() }

    #if DEBUG
    func rawFeedDiagnosticReport() async throws -> String {
        try await client.rawHomeFeedReport(credential: credential)
    }
    #endif

    private func save<Value: Encodable & Sendable>(_ value: Value, key: String) {
        cacheWriter.save(value, scope: scope, key: key)
    }
}
