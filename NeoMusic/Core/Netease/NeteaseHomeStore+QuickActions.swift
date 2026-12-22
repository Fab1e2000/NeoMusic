import Foundation

extension NeteaseHomeStore {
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

    var hotChart: NeteaseHomeFeed.Resource? {
        let chartResources = (charts?.resources ?? [])
            + (feed?.blocks.first { $0.category == .charts }?.resources ?? [])
        return chartResources.first {
            ["热歌榜", "云音乐热歌榜", "NeoMusic 热歌榜"].contains($0.title) && ["list", "playlist"].contains($0.resourceType?.lowercased() ?? "")
        }
    }
    var radarPlaylist: NeteaseHomeFeed.Resource? {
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

    var currentDailySnapshot: NeteaseDailySnapshot? {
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
                .compactMap { NeteaseSongPayload.realText($0.name) }
            let fallback = NeteaseSongPayload.realText(song.artist)
            let candidates = credits.isEmpty ? (fallback.map { [$0] } ?? []) : credits
            for name in candidates {
                if !names.contains(name) {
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

    func refreshFeedPreviewCovers(revision: UUID, force: Bool) async {
        guard revision == generation, !Task.isCancelled else { return }
        async let radar: Void = refreshQuickActionPreview(id: heroRadarPlaylistID, trackLimit: 18, force: force)
        async let memories: Void = refreshMemoryPlaylistPreviews(force: force)
        _ = await (radar, memories)
    }

    func refreshChartPreviewCovers(force: Bool) async {
        async let hot: Void = refreshQuickActionPreview(id: hotChart?.numericID, trackLimit: 12, force: force)
        async let chartCovers: Void = refreshChartFirstSongCovers(force: force)
        _ = await (hot, chartCovers)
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
            if let coverURL = resolvedPlaylistArtworkURL(id: id) {
                requestArtwork([coverURL], demand: .standard)
            }
            onChange?()
            requestDisplayedArtwork()
        } catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
        }
    }

    func refreshRoaming(force: Bool) async {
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
                    guard let resource = hotChart, let playlist = Self.playlist(resource) else {
                        throw NeteaseHomeActionError.noHotChart
                    }
                    result = .playlist(playlist)
                case .privateRadar:
                    if radarPlaylist == nil { await refresh(force: true) }
                    try Task.checkCancellation()
                    guard let resource = radarPlaylist, let playlist = Self.playlist(resource) else {
                        if let feedError { throw NeteaseHomeActionError.requestFailed(feedError) }
                        throw NeteaseHomeActionError.noRadar
                    }
                    result = .playlist(playlist)
                case .heartMode:
                    guard let credential else { throw NeteaseHomeActionError.loginRequired }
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
                              let fetched = try? await client.songs(ids: [cardSeedID], credential: credential).first(where: { $0.id == cardSeedID && !$0.unavailable }) {
                        seed = fetched
                    } else {
                        seed = try await loadLikedSeed(credential: credential)
                    }
                    try Task.checkCancellation()
                    guard generation == revision else { throw CancellationError() }
                    likedSeedID = seed.id; likedSongs[seed.id] = seed; referencedSongs[seed.id] = seed
                    let intelligence = try await client.intelligenceModeSongs(playlistID: playlistID, seedSongID: seed.id, credential: credential)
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
    static func playlist(_ resource: NeteaseHomeFeed.Resource) -> NeteaseMusicPlaylist? {
        guard let id = resource.numericID else { return nil }
        return .init(id: id, title: resource.title, creator: resource.uiElement?.subTitle?.title ?? "",
                     creatorID: 0, artworkURL: resource.artworkURL, trackCount: 0, isFavorites: false)
    }
}
