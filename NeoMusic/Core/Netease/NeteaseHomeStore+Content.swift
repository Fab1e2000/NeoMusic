import Foundation

extension NeteaseHomeStore {
    func refreshCharts(credential: NeteaseCredential?, revision: UUID) async {
        do {
            let value = try await client.homeCharts(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            charts = value; chartsError = nil; save(value, key: "home-charts"); onChange?(); requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if sessionScope.isCurrent(revision) { chartsError = error.localizedDescription; onChange?() }
        }
    }
    func refreshFollowed(credential: NeteaseCredential?, revision: UUID) async {
        guard let credential else { return }
        do {
            let value = try await client.followedArtistReleases(credential: credential, cached: followedReleases,
                onAuthenticationRequired: sessionScope.authenticationHandler(signedIn: true))
            try Task.checkCancellation()
            guard generation == revision else { return }
            followedReleases = value; followedReleasesError = nil; save(value, key: "home-followed"); onChange?(); requestDisplayedArtwork()
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if sessionScope.isCurrent(revision) {
                followedReleasesError = error.localizedDescription; onChange?()
            }
        }
    }

    func refreshFeed(credential: NeteaseCredential?, revision: UUID, force: Bool) async {
        do {
            let shouldShuffle = force && feed?.heroCards != nil
            let value = try await client.homeRecommendFeed(credential: credential, refresh: shouldShuffle)
            try Task.checkCancellation()
            guard generation == revision else { return }
            save(value, key: "feed")
            publishFeed(value)
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: credential != nil)
            if sessionScope.isCurrent(revision) { feedError = error.localizedDescription; onChange?() }
        }
    }

    private func publishFeed(_ value: NeteaseHomeFeed) {
        feed = value; feedError = nil
        rebuildSongCatalog()
        onChange?()
        requestDisplayedArtwork()
    }

    func refreshRecommendations(credential: NeteaseCredential?, revision: UUID) async {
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
            if sessionScope.isCurrent(revision) { recommendationsError = error.localizedDescription; onChange?() }
        }
    }
    func refreshDaily(credential: NeteaseCredential?, revision: UUID) async {
        guard let credential, sessionScope.isCurrent(revision) else { return }
        let date = Self.day(now())
        if let pending = dailyRefresh, pending.day == date {
            await pending.task.value
            return
        }
        dailyRefresh?.task.cancel()
        let task = sessionScope.task { [self] in
            defer {
                if generation == revision, !Task.isCancelled { dailyRefresh = nil }
            }
            await loadDaily(credential: credential, revision: revision, date: date)
        }
        dailyRefresh = (date, task)
        await task.value
    }

    private func loadDaily(credential: NeteaseCredential, revision: UUID, date: String) async {
        do {
            try Task.checkCancellation()
            let songs = try await client.dailyRecommendations(credential: credential)
            try Task.checkCancellation()
            guard generation == revision else { return }
            let previous = cache.snapshots[date]
            let snapshotID = (previous?.songs.map(\.id) == songs.map(\.id)) ? (previous?.id ?? UUID().uuidString) : UUID().uuidString
            let snapshot = NeteaseDailySnapshot(date: date, songs: songs, id: snapshotID)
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
            requestArtwork(songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), notifyCached: false, demand: .prefetch)
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if sessionScope.isCurrent(revision) { dailyError = error.localizedDescription; onChange?() }
        }
    }
    func refreshStyleDaily(credential: NeteaseCredential?, revision: UUID) async {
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
                id: (sameContent ? previous?.id : nil) ?? UUID().uuidString
            )
            styleDaily = snapshot
            styleDailyError = nil
            rebuildSongCatalog()
            save(snapshot, key: "style-daily:" + date)
            onChange?()
            requestDisplayedArtwork()
            requestArtwork(fetched.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), notifyCached: false, demand: .prefetch)
        } catch is CancellationError {} catch {
            sessionScope.report(error, revision: revision, signedIn: true)
            if sessionScope.isCurrent(revision) {
                styleDailyError = error.localizedDescription
                onChange?()
            }
        }
    }

    func refreshStyleCategoriesIfNeeded(credential: NeteaseCredential?, revision: UUID, force: Bool) async {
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
            requestArtwork(fetched.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), notifyCached: false, demand: .prefetch)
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
    func rebuildSongCatalog() {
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
    nonisolated static func matches(_ snapshot: NeteaseDailySnapshot, key: String) -> Bool {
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
            try await artworkCache.imageURL(for: remote, scope: owner, demand: .foreground)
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

    func joinDetail(_ id: Int64) async throws -> NeteasePlaylistDetail? {
        guard let task = detailTasks[id] else { return nil }
        let revision = generation
        do { return try await existing(task) }
        catch is CancellationError {
            try Task.checkCancellation()
            guard revision == generation else { throw CancellationError() }
            return nil
        }
    }

    func existing(_ task: Task<NeteasePlaylistDetail, Error>) async throws -> NeteasePlaylistDetail {
        let revision = generation
        let value = try await task.value
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        return value
    }

    func fetchDetail(id: Int64, refresh: Bool = false, preloadArtwork: Bool = true, publish: Bool = true,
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
            if preloadArtwork { requestArtwork([value.playlist.artworkURL].compactMap { $0 } + value.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL), notifyCached: false, demand: .prefetch) }
            return value
        }
        detailTasks[id] = task
        return try await existing(task)
    }
    func cachedArtworkURL(remote: URL) -> URL? { artworkLoader.cachedURL(remote) }
    func cachedArtworkFile(_ remote: URL) async -> URL? { await artworkLoader.cachedFile(remote) }
    func resolveArtworkFile(_ remote: URL, cachedOnly: Bool = false) async -> URL? {
        await artworkLoader.resolveFile(remote, cachedOnly: cachedOnly)
    }

    func ribbonArtworkFile(_ remote: URL) async -> URL? {
        if let file = cachedArtworkURL(remote: remote) { return file }
        let revision = generation
        requestArtwork([remote], notifyCached: false)
        guard let pending = artworkLoader.task(for: remote) else { return nil }
        await pending.value
        guard sessionScope.isCurrent(revision) else { return nil }
        if let file = cachedArtworkURL(remote: remote) { return file }

        // Animated cards have no image view to retry a failed cover load.
        do { try await Task.sleep(for: .seconds(1)) } catch { return nil }
        guard sessionScope.isCurrent(revision) else { return nil }
        return await resolveArtworkFile(remote)
    }

    func requestDisplayedArtwork() {
        let heroURLs = heroCards.compactMap(\.artworkURL)
            + heroCards.flatMap { ($0.artists ?? []).compactMap(\.artworkURL) }
            + heroReleaseCandidates.compactMap(\.resource.artworkURL)
            + heroFeaturedPlaylists.compactMap(\.artworkURL)
            + [fallbackSimilarSeedSong?.artworkURL].compactMap { $0 }
        let memoryDetailURLs = memoryPlaylistIDs.compactMap { cachedDetail(id: $0)?.playlist.artworkURL }
        let urls = heroURLs
            + memoryDetailURLs
            + displayFeedBlocks.flatMap { $0.resources.compactMap(\.artworkURL) }
            + NeteaseHomeQuickAction.allCases.compactMap { quickActionArtwork($0) }
        requestArtwork(urls, notifyCached: false, demand: .prefetch)
    }

    func requestArtwork(_ urls: [URL], notifyCached: Bool = true, demand: NeteaseArtworkCache.Demand = .standard) {
        artworkLoader.request(urls, notifyCached: notifyCached, demand: demand)
    }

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

    func save<Value: Encodable & Sendable>(_ value: Value, key: String) {
        cacheWriter.save(value, scope: scope, key: key)
    }
}
