import Foundation
import Observation
import Network

@MainActor @Observable
final class NeteaseMusicStore {
    private(set) var userID: Int64?
    private(set) var playlists: [NeteaseMusicPlaylist] = []
    private(set) var songs: [Int64: NeteaseMusicSong] = [:]
    private(set) var playlistTracks: [Int64: [Int64]] = [:]
    private(set) var likedSongRevision = 0
    private(set) var likedIDs: Set<Int64> = []
    private(set) var likedAt: [Int64: Date] = [:]
    private var hasCompleteLikes = false
    private var individuallyKnownLikes: Set<Int64> = []
    @ObservationIgnored private var confirmedLikes: Set<Int64> = []
    @ObservationIgnored private var confirmedLikeDates: [Int64: Date] = [:]
    private var pendingLikes: [Int64: FavoriteEdit] = [:]
    @ObservationIgnored private var favoriteTasks: [Int64: Task<Void, Error>] = [:]
    @ObservationIgnored private var favoriteWriteRevision = 0
    @ObservationIgnored private var favoriteRevisions: [Int64: Int] = [:]

    func knownFavorite(songID: Int64) -> Bool? {
        guard userID != nil else { return nil }
        if likedIDs.contains(songID) { return true }
        if hasCompleteLikes || pendingLikes[songID] != nil || individuallyKnownLikes.contains(songID) { return false }
        return nil
    }

    private(set) var error: String?
    private(set) var isLoading = false
    private(set) var loadingPlaylists: Set<Int64> = []
    private(set) var playlistErrors: [Int64: String] = [:]
    private(set) var morePlaylistIDs: Set<Int64> = []
    var wifiQuality: NeteaseMusicQuality = .lossless {
        didSet {
            defaults.set(wifiQuality.rawValue, forKey: AppDefaultsKey.neteaseWiFiQuality)
            if !isCellular, wifiQuality != oldValue { onQualityChange?() }
        }
    }
    var cellularQuality: NeteaseMusicQuality = .high {
        didSet {
            defaults.set(cellularQuality.rawValue, forKey: AppDefaultsKey.neteaseCellularQuality)
            if isCellular, cellularQuality != oldValue { onQualityChange?() }
        }
    }
    private(set) var isOffline = false
    private(set) var isCellular = false
    private var playbackQuality: NeteaseMusicQuality { isCellular ? cellularQuality : wifiQuality }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onArtworkChange: ((Set<URL>) -> Void)?
    var sessionRevision: UUID { generation }
    @ObservationIgnored var onSessionInvalidated: (() -> Void)?
    @ObservationIgnored var onQualityChange: (() -> Void)?
    @ObservationIgnored private let client: NeteaseMusicClient
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let autoMixFiles: NeteaseAutoMixFiles
    let streamCache: OnlineAudioCacheStore
    @ObservationIgnored private let pages: NeteasePageCache
    @ObservationIgnored private let artworkLoader: ScopedArtworkLoader
    @ObservationIgnored private let cacheWriter: KeyedPageCacheWriter
    private var artworkCache: NeteaseArtworkCache { artworkLoader.cache }
    @ObservationIgnored private var credential: NeteaseCredential?
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    private var generation: UUID { sessionScope.revision }
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var details: [Int64: NeteasePlaylistDetail] = [:]
    @ObservationIgnored private var restoredPlaylists: Set<Int64> = []
    @ObservationIgnored private var detailDates: [Int64: Date] = [:]
    @ObservationIgnored private var failedLoads: [Int64: LoadMode] = [:]
    @ObservationIgnored private var refreshedAt: Date?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshIsForced = false
    @ObservationIgnored private var listWriteRevision = UUID()
    @ObservationIgnored private var writingPlaylistIDs: Set<Int64> = []
    @ObservationIgnored private var detailTasks: [Int64: Task<Bool, Never>] = [:]
    @ObservationIgnored private var lyricCache: [Int64: NeteaseMusicLyrics] = [:]
    @ObservationIgnored private var playbackReportChain: Task<Void, Never>?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var nonCellularMonitor: NWPathMonitor?

    init(client: NeteaseMusicClient = NeteaseMusicClient(), directory: URL? = nil, defaults: UserDefaults = .standard,
         artworkSession: URLSession? = nil, artworkCache: NeteaseArtworkCache? = nil) {
        self.client = client; self.defaults = defaults
        let directory = directory ?? AppStoragePaths.neteaseMusicCache
        self.directory = directory
        pages = NeteasePageCache(directory: directory)
        autoMixFiles = NeteaseAutoMixFiles(directory: directory.appendingPathComponent("AutoMix", isDirectory: true))
        streamCache = OnlineAudioCacheStore(directory: directory.appendingPathComponent("StreamCache", isDirectory: true), defaults: defaults)
        let artwork = artworkCache ?? artworkSession.map { NeteaseArtworkCache(directory: directory.appendingPathComponent("Artwork"), session: $0) } ?? .shared
        artworkLoader = ScopedArtworkLoader(cache: artwork, session: sessionScope)
        cacheWriter = KeyedPageCacheWriter(cache: pages, session: sessionScope)
        wifiQuality = NeteaseMusicQuality(rawValue: defaults.string(forKey: AppDefaultsKey.neteaseWiFiQuality) ?? "") ?? .lossless
        cellularQuality = NeteaseMusicQuality(rawValue: defaults.string(forKey: AppDefaultsKey.neteaseCellularQuality) ?? "") ?? .high
        monitor.pathUpdateHandler = { [weak self] path in
            let offline = path.status == .unsatisfied
            let cellular = path.usesInterfaceType(.cellular)
            Task { @MainActor [weak self] in
                if self?.isOffline != offline {
                    self?.isOffline = offline
                    self?.onChange?()
                }
                self?.updateNetworkType(isCellular: cellular)
            }
        }
        monitor.start(queue: DispatchQueue(label: "NeoMusic.NetworkQuality"))
        artworkLoader.scope = { [weak self] in self?.userID.map(String.init) }
        artworkLoader.isReady = { [weak self] in self?.restored == true }
        artworkLoader.onChange = { [weak self] in self?.onArtworkChange?($0) }
    }

    isolated deinit {
        monitor.cancel()
        nonCellularMonitor?.cancel()
    }

    func activate(_ session: NeteaseSavedSession?, refresh: Bool = true) async {
        guard !Task.isCancelled else { return }
        guard let session else { await invalidate(); return }
        if !restored || userID != session.profile.userID || credential != session.credential {
            let revision = await resetSession()
            guard sessionScope.isCurrent(revision) else { return }
            userID = session.profile.userID; credential = session.credential
            autoMixFiles.open(owner: session.profile.userID)
            streamCache.open(owner: session.profile.userID)
            let scope = String(session.profile.userID)
            let summary = try? await pages.load(Summary.self, scope: scope, key: "library")
            guard revision == generation, !Task.isCancelled else { return }
            var backfillFavoritesPreview = false
            if let summary {
                playlists = summary.playlists
                confirmedLikes = summary.liked
                confirmedLikeDates = summary.times
                hasCompleteLikes = summary.hasCompleteLikes ?? false
                individuallyKnownLikes = summary.individuallyKnownLikes ?? []
                publishFavorites()
                if let favorites = playlists.first(where: \.isFavorites) {
                    let read = favoriteWriteRevision
                    var preview = summary.favoritesPreview
                    if preview == nil {
                        preview = try? await pages.load(NeteasePlaylistDetail.self, scope: scope, key: "playlist:\(favorites.id)")
                    }
                    guard revision == generation, !Task.isCancelled else { return }
                    if let preview, preview.playlist.id == favorites.id, !restoredPlaylists.contains(favorites.id) {
                        apply(Self.firstPage(preview), persist: false, favoriteRead: read)
                    }
                    backfillFavoritesPreview = summary.favoritesPreview == nil
                }
            }
            guard generation == revision, !Task.isCancelled else { return }
            restored = true
            if backfillFavoritesPreview { saveSummary() }
            onChange?()
        }
        if refresh { await self.refresh() }
    }

    func updateNetworkType(isCellular cellular: Bool) {
        guard isCellular != cellular else { return }
        let previous = playbackQuality
        isCellular = cellular
        if playbackQuality != previous { onQualityChange?() }
    }

    func observeNonCellularPath(_ update: @escaping @MainActor @Sendable (Bool) -> Void) {
        nonCellularMonitor?.cancel()
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
        nonCellularMonitor = monitor
        monitor.pathUpdateHandler = { [weak monitor] _ in
            Task { @MainActor in
                guard let monitor else { return }
                update(monitor.currentPath.status == .unsatisfied)
            }
        }
        monitor.start(queue: DispatchQueue(label: "NeoMusic.DownloadNetwork"))
    }

    func invalidate() async { _ = await resetSession() }

    private func resetSession() async -> UUID {
        let hadSession = restored || userID != nil
        let priorOwner = userID
        autoMixFiles.revoke()
        streamCache.revoke()
        let revision = sessionScope.advance()
        credential = nil; userID = nil; restored = false
        var pending = SessionTaskBag()
        detailTasks.removeAll()
        refreshTask = nil
        refreshIsForced = false
        writingPlaylistIDs.removeAll()
        favoriteTasks.removeAll()
        pendingLikes.removeAll()
        favoriteRevisions.removeAll()
        favoriteWriteRevision = 0
        if let reportTask = playbackReportChain {
            pending.insert(reportTask)
            playbackReportChain = nil
        }
        artworkLoader.takePending(into: &pending)
        cacheWriter.takePending(into: &pending)
        if hadSession { onSessionInvalidated?() }
        let drain = sessionScope.cancelAndDrain(pending)
        await drain.value
        if let priorOwner {
            autoMixFiles.remove(owner: priorOwner)
            streamCache.remove(owner: priorOwner)
        }
        guard generation == revision else { return revision }
        confirmedLikes = []; confirmedLikeDates = [:]; hasCompleteLikes = false; individuallyKnownLikes = []
        playlists = []; songs = [:]; playlistTracks = [:]; likedIDs = []; likedAt = [:]; lyricCache = [:]
        details = [:]; restoredPlaylists = []; detailDates = [:]; failedLoads = [:]; refreshedAt = nil; morePlaylistIDs = []
        isLoading = false; loadingPlaylists = []; playlistErrors = [:]; error = nil; onChange?()
        return revision
    }

    private func run<T: Sendable>(_ operation: @escaping @MainActor (NeteaseCredential) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let credential else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        let resultTask = sessionScope.throwingTask { try await operation(credential) }
        return try await withTaskCancellationHandler {
            let value: T
            do { value = try await resultTask.value } catch {
                guard generation == revision else { throw CancellationError() }
                sessionScope.report((error as? NeteasePartialTrackWrite)?.cause ?? error, revision: revision, signedIn: true)
                throw error
            }
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            return value
        } onCancel: { resultTask.cancel() }
    }

    func refresh(force: Bool = false) async {
        guard let userID, !Task.isCancelled else { return }
        let revision = generation
        while let existing = refreshTask {
            let existingForced = refreshIsForced
            await existing.value
            guard generation == revision, !Task.isCancelled else { return }
            if !force || existingForced { return }
        }
        if !force, let refreshedAt, Date().timeIntervalSince(refreshedAt) < 300 { return }
        let task = sessionScope.task { [self] in
            let interval = PerformanceDiagnostics.begin("MusicRefresh")
            defer { PerformanceDiagnostics.end("MusicRefresh", interval) }
            isLoading = true; error = nil; onChange?()
            defer {
                if generation == revision {
                    refreshTask = nil
                    refreshIsForced = false
                    isLoading = false
                    onChange?()
                }
            }
            async let listsReady = refreshPlaylists(userID: userID, revision: revision)
            async let likesReady = refreshLikes(userID: userID, revision: revision)
            let success = await (listsReady, likesReady)
            guard generation == revision, !Task.isCancelled else { return }
            if success.0 && success.1 { refreshedAt = Date() }
            if let favorites = playlists.first(where: \.isFavorites) { await loadPlaylist(id: favorites.id, force: force) }
        }
        refreshTask = task
        refreshIsForced = force
        await task.value
    }

    private func refreshPlaylists(userID: Int64, revision: UUID) async -> Bool {
        let start = listWriteRevision
        do {
            let value = try await run { [client] in try await client.playlists(userID: userID, credential: $0) }
            guard generation == revision, !Task.isCancelled else { return false }
            guard listWriteRevision == start else { return true }
            playlists = value; saveSummary(); onChange?()
            requestArtwork(value.prefix(6).compactMap(\.artworkURL))
            PerformanceDiagnostics.event("NetworkContentReady")
            return true
        } catch is CancellationError { return false }
        catch { if generation == revision { self.error = error.localizedDescription; onChange?() }; return false }
    }

    private func refreshLikes(userID: Int64, revision: UUID) async -> Bool {
        let read = favoriteWriteRevision
        do {
            var value = try await run { [client] in try await client.likedIDs(userID: userID, credential: $0) }
            guard sessionScope.isCurrent(revision) else { return false }
            for id in protectedFavorites(since: read) {
                if confirmedLikes.contains(id) { value.insert(id) } else { value.remove(id) }
            }
            confirmedLikes = value
            confirmedLikeDates = confirmedLikeDates.filter { value.contains($0.key) }
            hasCompleteLikes = true
            individuallyKnownLikes = []
            publishFavorites()
            saveSummary(); onChange?()
            return true
        } catch is CancellationError { return false }
        catch { if generation == revision { self.error = error.localizedDescription; onChange?() }; return false }
    }

    private func presentedDetail(id: Int64) -> NeteasePlaylistDetail? {
        guard let detail = details[id] else { return nil }
        guard detail.playlist.isFavorites, detail.playlist.creatorID == userID, !pendingLikes.isEmpty else { return detail }
        return updatingFavoriteDetail(detail, edits: Array(pendingLikes.values))
    }

    func hasReceivedPlaylistPage(id: Int64) -> Bool {
        presentedDetail(id: id)?.hasInitialPage == true
    }

    func hasMorePlaylist(id: Int64) -> Bool {
        if let detail = presentedDetail(id: id) { return !detail.isComplete }
        return playlists.first(where: { $0.id == id }).map { $0.trackCount > 0 } ?? false
    }
    func playlistTotalCount(id: Int64) -> Int {
        presentedDetail(id: id)?.orderedTrackIDs.count ?? playlists.first(where: { $0.id == id })?.trackCount ?? 0
    }

    func loadFavorites(force: Bool = false) async {
        guard let favoritesID = await loadFavoritesPreview(force: force) else { return }
        _ = await completePlaylist(id: favoritesID)
    }

    @discardableResult
    func loadFavoritesPreview(force: Bool = false) async -> Int64? {
        guard userID != nil, !Task.isCancelled else { return nil }
        let revision = generation
        await refresh(force: force)
        guard revision == generation, !Task.isCancelled,
              let favorites = playlists.first(where: \.isFavorites) else { return nil }
        if force, playlistErrors[favorites.id] != nil { return nil }
        await loadPlaylist(id: favorites.id)
        guard revision == generation, !Task.isCancelled, playlistErrors[favorites.id] == nil else { return nil }
        return favorites.id
    }

    func loadPlaylist(id: Int64, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if let existing = detailTasks[id] { _ = await existing.value; return }
        if !force, let failed = failedLoads[id] { _ = await load(id: id, mode: failed); return }
        if !force, hasReceivedPlaylistPage(id: id), let date = detailDates[id], Date().timeIntervalSince(date) < 300 { return }
        _ = await load(id: id, mode: .refresh)
    }

    func loadMorePlaylist(id: Int64) async {
        let revision = generation, offset = details[id]?.nextOffset
        if let existing = detailTasks[id] {
            _ = await existing.value
            guard revision == generation, !Task.isCancelled else { return }
            if details[id]?.nextOffset != offset { return }
        }
        guard !Task.isCancelled else { return }
        guard details[id]?.isComplete == false else { return }
        _ = await load(id: id, mode: .more)
    }

    @discardableResult
    func completePlaylist(id: Int64) async -> Bool {
        let revision = generation
        guard !Task.isCancelled else { return false }
        if details[id]?.isComplete == true { return true }
        if let existing = detailTasks[id] { _ = await existing.value }
        guard revision == generation, !Task.isCancelled else { return false }
        if details[id]?.isComplete == true { return true }
        let completed = await load(id: id, mode: .complete)
        return completed && revision == generation && !Task.isCancelled
    }

    func adoptCachedPlaylist(_ detail: NeteasePlaylistDetail, ownerID: Int64, revision: UUID) {
        guard ownerID == userID, revision == generation, !Task.isCancelled,
              details[detail.playlist.id] == nil, detailTasks[detail.playlist.id] == nil else { return }
        restoredPlaylists.insert(detail.playlist.id)
        apply(detail, persist: false)
        onChange?()
    }

    func resolveReferencedSongs(ids: Set<Int64>) async -> [NeteaseMusicSong] {
        guard userID != nil, !Task.isCancelled else { return [] }
        let requested = ids.filter { $0 > 0 }
        let available = requested.compactMap { songs[$0] }.filter { !$0.unavailable && $0.artworkURL != nil }
        let missing = requested.subtracting(available.map(\.id)).sorted()
        guard !missing.isEmpty else { return available }
        do {
            var resolved: [NeteaseMusicSong] = []
            for start in stride(from: 0, to: missing.count, by: 100) {
                let batch = Array(missing[start..<min(start + 100, missing.count)])
                let values = try await run { [client] in try await client.songs(ids: batch, credential: $0) }
                resolved += values.filter { requested.contains($0.id) && !$0.unavailable }
            }
            var changed = false
            for song in resolved where songs[song.id] != song {
                songs[song.id] = song
                if likedIDs.contains(song.id) { likedSongRevision &+= 1 }
                changed = true
            }
            if changed { onChange?() }
            return available + resolved
        } catch { return [] }
    }

    func restoreCachedSongs(ids: Set<Int64>) async -> [NeteaseMusicSong] {
        guard let userID, !Task.isCancelled else { return [] }
        let available = ids.sorted().compactMap { songs[$0] }
        let missing = ids.subtracting(available.map(\.id))
        guard !missing.isEmpty else { return available }
        let scope = String(userID)
        do {
            let restored = try await run { [pages] _ in
                try await Self.findCachedSongs(ids: missing, pages: pages, scope: scope)
            }
            return available + restored
        } catch { return [] }
    }

    @concurrent private static func findCachedSongs(ids: Set<Int64>, pages: NeteasePageCache, scope: String) async throws -> [NeteaseMusicSong] {
        let found: [Int64: NeteaseMusicSong] = try await pages.reduceEntries(
            NeteasePlaylistDetail.self, scope: scope, prefix: "playlist:", into: [Int64: NeteaseMusicSong]()
        ) { found, _, detail in
            for song in detail.songs where ids.contains(song.id) {
                found[song.id] = song
                if found.count == ids.count { return false }
            }
            return found.count < ids.count
        }
        return ids.sorted().compactMap { found[$0] }
    }

    private enum LoadMode { case refresh, more, complete }

    private func load(id: Int64, mode: LoadMode) async -> Bool {
        guard !writingPlaylistIDs.contains(id), !Task.isCancelled else { return false }
        if let existing = detailTasks[id] { return await existing.value }
        let revision = generation
        let task = sessionScope.task { [self] in
            defer { if generation == revision { detailTasks.removeValue(forKey: id) } }
            return await performLoadPlaylist(id: id, mode: mode)
        }
        detailTasks[id] = task
        return await task.value
    }

    private func performLoadPlaylist(id: Int64, mode: LoadMode) async -> Bool {
        loadingPlaylists.insert(id); playlistErrors[id] = nil; failedLoads[id] = nil; onChange?()
        let revision = generation
        defer { if generation == revision { loadingPlaylists.remove(id); onChange?() } }
        do {
            try await restorePlaylist(id: id)
            let existing = details[id]
            if mode != .refresh, existing?.isComplete == true { return true }
            let read = favoriteWriteRevision
            let detail = try await run { [client] credential in
                switch mode {
                case .refresh:
                    return try await client.detail(id: id, credential: credential, trackLimit: max(NeteasePlaylistDetail.initialPageSize, existing?.nextOffset ?? 0), prefetched: existing?.songs ?? [])
                case .more:
                    guard let existing else { throw NeteaseAccountError.invalidResponse }
                    return try await client.loadMore(existing, credential: credential)
                case .complete:
                    guard let existing else { return try await client.detail(id: id, credential: credential) }
                    return try await client.complete(existing, credential: credential)
                }
            }
            apply(detail, favoriteRead: read)
            if mode == .refresh { detailDates[id] = Date() }
            PerformanceDiagnostics.event("NetworkContentReady"); onChange?()
            requestArtwork([detail.playlist.artworkURL].compactMap { $0 } + detail.songs.prefix(NeteaseArtworkPrefetch.detailSongs).compactMap(\.artworkURL))
            return true
        } catch is CancellationError { return false }
        catch { if generation == revision { playlistErrors[id] = error.localizedDescription; failedLoads[id] = mode; onChange?() }; return false }
    }

    func loadedPlaylistCover(id: Int64) -> URL? {
        details[id]?.displayArtworkURL(ownerID: userID)
    }

    func cachedPlaylistCoverFile(id: Int64) async -> URL? {
        guard let owner = userID else { return nil }
        let revision = sessionRevision
        let remote: URL?
        if let detail = details[id] { remote = detail.displayArtworkURL(ownerID: owner) }
        else {
            let detail = try? await pages.load(NeteasePlaylistDetail.self, scope: String(owner), key: "playlist:\(id)")
            remote = detail?.displayArtworkURL(ownerID: owner)
        }
        guard revision == sessionRevision, let remote, !Task.isCancelled else { return nil }
        return await cachedArtworkFile(remote)
    }

    private func restorePlaylist(id: Int64) async throws {
        try Task.checkCancellation()
        guard !restoredPlaylists.contains(id), let userID else { return }
        let scope = String(userID)
        let read = favoriteWriteRevision
        let cached = try await run { [pages] _ in
            try? await pages.load(NeteasePlaylistDetail.self, scope: scope, key: "playlist:\(id)")
        }
        guard restoredPlaylists.insert(id).inserted else { return }
        if let cached {
            apply(cached, persist: false, favoriteRead: read)
            onChange?()
        }
    }

    static func firstPage(_ detail: NeteasePlaylistDetail) -> NeteasePlaylistDetail {
        let count = min(NeteasePlaylistDetail.initialPageSize, detail.nextOffset)
        let ids = Set(detail.orderedTrackIDs.prefix(count))
        return .init(playlist: detail.playlist, songs: Array(detail.songs.prefix(count)),
                     addedTimes: detail.addedTimes.filter { ids.contains($0.key) },
                     trackIDs: detail.orderedTrackIDs, loadedTrackCount: count)
    }

    private func apply(_ incoming: NeteasePlaylistDetail, persist: Bool = true, favoriteRead: Int? = nil) {
        var detail = incoming
        if let favoriteRead, incoming.playlist.isFavorites, incoming.playlist.creatorID == userID {
            let protected = protectedFavorites(since: favoriteRead)
            let edits = protected.map { id in
                FavoriteEdit(songID: id, liked: confirmedLikes.contains(id), date: confirmedLikeDates[id],
                             revision: favoriteRevisions[id] ?? 0)
            }
            detail = updatingFavoriteDetail(incoming, edits: edits)
        }
        let id = detail.playlist.id
        let favorites = detail.playlist.isFavorites && detail.playlist.creatorID == userID
        let likedContentChanged = detail.songs.contains { song in
            (favorites || likedIDs.contains(song.id)) && songs[song.id] != song
        }
        details[id] = detail
        if let owner = userID, detail.playlist.isManageable(by: owner),
           let index = playlists.firstIndex(where: { $0.id == id }),
           persist || playlists[index].privacy == nil {
            playlists[index] = detail.playlist
            if persist { saveSummary() }
        }
        if !favorites { playlistTracks[id] = detail.songs.map(\.id) }
        for song in detail.songs {
            if song.unavailable, songs[song.id]?.unavailable == false { continue }
            songs[song.id] = song
        }
        if likedContentChanged { likedSongRevision &+= 1 }
        if detail.isComplete { morePlaylistIDs.remove(id) } else { morePlaylistIDs.insert(id) }
        if favorites {
            confirmedLikeDates.merge(detail.addedTimes) { _, date in date }
            publishFavorites(playlistID: id)
        }
        if persist {
            restoredPlaylists.insert(id)
            save(detail, key: "playlist:\(id)")
            if detail.playlist.isFavorites { saveSummary() }
        }
    }

    func setPlaylistSubscribed(id: Int64, subscribed: Bool) async throws {
        guard let userID else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        guard writingPlaylistIDs.insert(id).inserted else { throw PlaylistWriteFailure.message("这张歌单正在保存，请稍后重试。") }
        defer { if generation == revision { writingPlaylistIDs.remove(id) } }
        var failure: Error?
        do {
            try await run { [client] in try await client.setPlaylistSubscribed(id: id, subscribed: subscribed, credential: $0) }
        } catch is CancellationError { throw CancellationError() }
        catch {
            guard generation == revision else { throw CancellationError() }
            guard NeteaseAccountError.shouldReconcileWrite(after: error) else { throw error }
            failure = error
        }
        let readVersion = listWriteRevision
        let value = try await run { [client] in try await client.playlists(userID: userID, credential: $0) }
        guard generation == revision, !Task.isCancelled else { throw CancellationError() }
        let confirmed = value.first { $0.id == id && $0.isSubscribed == true }
        guard (confirmed != nil) == subscribed else { throw failure ?? NeteaseAccountError.invalidResponse }
        if listWriteRevision == readVersion {
            playlists = value
        } else if let confirmed {
            if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = confirmed }
            else { playlists.append(confirmed) }
        } else {
            playlists.removeAll { $0.id == id && $0.isSubscribed == true }
        }
        listWriteRevision = UUID()
        saveSummary(); onChange?()
    }

    private struct FavoriteEdit {
        let songID: Int64
        let liked: Bool
        let date: Date?
        let revision: Int
    }

    private func protectedFavorites(since revision: Int) -> Set<Int64> {
        Set(favoriteRevisions.compactMap { $0.value > revision ? $0.key : nil })
    }

    func setLiked(songID: Int64, liked: Bool) async throws {
        try Task.checkCancellation()
        guard let userID, restored else { throw NeteaseAccountError.authenticationRequired }
        let session = generation
        let previous = favoriteTasks[songID]
        favoriteWriteRevision += 1
        let existingDate = likedIDs.contains(songID) ? likedAt[songID] : nil
        let edit = FavoriteEdit(songID: songID, liked: liked,
                                date: liked ? (existingDate ?? Date()) : nil, revision: favoriteWriteRevision)
        pendingLikes[songID] = edit
        let task = sessionScope.throwingTask { [self] in
            _ = await previous?.result
            guard generation == session else { throw CancellationError() }
            var failure: Error?
            do {
                try Task.checkCancellation()
                try await writeFavorite(edit, owner: userID)
            } catch { failure = error }
            guard generation == session else { throw CancellationError() }
            let latest = pendingLikes[songID]?.revision == edit.revision
            if latest {
                favoriteTasks[songID] = nil
                pendingLikes[songID] = nil
            }
            if failure == nil {
                commitFavorite(edit)
            } else {
                publishFavorites()
            }
            onChange?()
            guard latest else { throw CancellationError() }
            if let failure { throw failure }
        }
        favoriteTasks[songID] = task
        publishFavorites()
        onChange?()
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func writeFavorite(_ edit: FavoriteEdit, owner: Int64) async throws {
        if let favorites = playlists.first(where: \.isFavorites) { try await restorePlaylist(id: favorites.id) }
        do {
            try await run { [client] in try await client.setLiked(id: edit.songID, liked: edit.liked, credential: $0) }
        } catch {
            let writeError = error
            guard !Task.isCancelled, NeteaseAccountError.shouldReconcileWrite(after: error),
                  let ids = try? await run({ [client] in try await client.likedIDs(userID: owner, credential: $0) }),
                  ids.contains(edit.songID) == edit.liked else { throw writeError }
        }
        if edit.liked, songs[edit.songID]?.unavailable != false,
           let favorites = playlists.first(where: \.isFavorites) {
            let single = NeteasePlaylistDetail(playlist: favorites, songs: [], addedTimes: [:], trackIDs: [edit.songID], loadedTrackCount: 0)
            if let resolved = try? await run({ [client] in try await client.complete(single, credential: $0) }) {
                for song in resolved.songs where !song.unavailable && songs[song.id] != song {
                    songs[song.id] = song
                    likedSongRevision &+= 1
                }
            }
        }
    }

    private func commitFavorite(_ edit: FavoriteEdit) {
        favoriteWriteRevision += 1
        favoriteRevisions[edit.songID] = favoriteWriteRevision
        if edit.liked { confirmedLikes.insert(edit.songID) } else { confirmedLikes.remove(edit.songID) }
        confirmedLikeDates[edit.songID] = edit.date
        if !hasCompleteLikes { individuallyKnownLikes.insert(edit.songID) }
        if let favorites = playlists.first(where: \.isFavorites), let detail = details[favorites.id] {
            apply(updatingFavoriteDetail(detail, edits: [edit]))
        } else {
            publishFavorites()
            saveSummary()
        }
    }

    private func publishFavorites(playlistID: Int64? = nil) {
        var ids = confirmedLikes
        var dates = confirmedLikeDates
        for edit in pendingLikes.values {
            if edit.liked { ids.insert(edit.songID) } else { ids.remove(edit.songID) }
            dates[edit.songID] = edit.date
        }
        if likedIDs != ids { likedIDs = ids }
        if likedAt != dates { likedAt = dates }
        if let id = playlistID ?? playlists.first(where: \.isFavorites)?.id, let detail = presentedDetail(id: id) {
            let projected = detail.songs.map(\.id)
            if playlistTracks[id] != projected {
                playlistTracks[id] = projected
                likedSongRevision &+= 1
            }
        }
    }

    private func updatingFavoriteDetail(_ detail: NeteasePlaylistDetail, edits: [FavoriteEdit]) -> NeteasePlaylistDetail {
        guard !edits.isEmpty else { return detail }
        var order = detail.orderedTrackIDs
        var times = detail.addedTimes
        var loaded = Set(detail.songs.map(\.id))
        var fetched = Set(order.prefix(detail.nextOffset))
        let existing = Dictionary(detail.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for edit in edits.sorted(by: { $0.revision < $1.revision }) {
            let id = edit.songID
            times[id] = edit.date
            if edit.liked {
                if !order.contains(id) {
                    let date = edit.date ?? .distantPast
                    let index = order.firstIndex { (times[$0] ?? .distantPast) <= date } ?? order.endIndex
                    order.insert(id, at: index)
                }
                if songs[id] != nil {
                    loaded.insert(id)
                    fetched.insert(id)
                }
            } else {
                order.removeAll { $0 == id }
                loaded.remove(id)
                fetched.remove(id)
            }
        }
        let values = order.compactMap { loaded.contains($0) ? (existing[$0] ?? songs[$0]) : nil }
        return NeteasePlaylistDetail(playlist: detail.playlist, songs: values, addedTimes: times,
                                     trackIDs: order, loadedTrackCount: order.prefix(while: fetched.contains).count)
    }

    func stream(songID: Int64) async throws -> NeteaseMusicStream {
        let quality = playbackQuality
        return try await run { [client] in try await client.stream(id: songID, quality: quality, credential: $0) }
    }
    func cachedStreamURL(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> URL? {
        streamCache.cachedFileURL(owner: owner, songID: songID, stream: stream)
    }
    func streamCacheConfiguration(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> OnlineStreamCachePlan {
        streamCache.makeStreamCacheConfiguration(owner: owner, songID: songID, stream: stream, isCellular: isCellular)
    }
    func autoMixSource(owner: Int64, songID: Int64, stream: NeteaseMusicStream) -> AutoMixRemoteSource? {
        guard NeteaseAutoMixFiles.supports(stream) else { return nil }
        let revision = generation
        let access = autoMixFiles.sessionAccess
        return AutoMixRemoteSource(version: stream.contentVersion) { [weak self] gate in
            guard let self else { throw CancellationError() }
            return try await self.acquireAutoMixFile(owner: owner, songID: songID, stream: stream,
                                                    revision: revision, access: access, gate: gate)
        }
    }

    private func acquireAutoMixFile(owner: Int64, songID: Int64, stream: NeteaseMusicStream, revision: UUID,
                                    access: AutoMixFileAccess, gate: AutoMixTransferGate) async throws -> AutoMixFileLease {
        guard userID == owner, sessionScope.isCurrent(revision) else { throw CancellationError() }
        return try await run { [self] credential in
            do {
                return try await autoMixFiles.acquire(owner: owner, songID: songID, stream: stream,
                                                      access: access, gate: gate)
            } catch let error where Self.isExpiredAutoMixURL(error) {
                guard let version = stream.contentVersion, await gate.isAllowed,
                      sessionScope.isCurrent(revision), !Task.isCancelled else { throw error }
                let renewed = try await client.stream(id: songID, quality: stream.quality, credential: credential)
                guard renewed.contentVersion == version, sessionScope.isCurrent(revision) else { throw error }
                return try await autoMixFiles.acquire(owner: owner, songID: songID, stream: renewed,
                                                      access: access, gate: gate)
            }
        }
    }

    private static func isExpiredAutoMixURL(_ error: any Error) -> Bool {
        guard let failure = error as? NeteaseAutoMixFileError else { return false }
        return failure == .expired
    }

    func lyrics(songID: Int64) async throws -> NeteaseMusicLyrics {
        try Task.checkCancellation()
        guard let userID else { throw NeteaseAccountError.authenticationRequired }
        if let cached = lyricCache[songID] { return cached }
        let scope = String(userID), key = "lyrics:\(songID)"
        let (lyrics, needsSave) = try await run { [pages, client] credential in
            if let cached = try? await pages.load(NeteaseMusicLyrics.self, scope: scope, key: key) {
                try Task.checkCancellation()
                return (cached, false)
            }
            try Task.checkCancellation()
            return (try await client.lyrics(id: songID, credential: credential), true)
        }
        lyricCache[songID] = lyrics
        if needsSave { save(lyrics, key: key) }
        return lyrics
    }
    func requestArtwork(_ urls: [URL]) { artworkLoader.request(urls) }
    func cachedArtworkURL(for remote: URL) -> URL? { cachedArtworkURL(remote) }
    func cachedArtworkURL(_ remote: URL) -> URL? { artworkLoader.cachedURL(remote) }
    func cachedArtworkFile(_ remote: URL) async -> URL? { await artworkLoader.cachedFile(remote) }
    func artwork(_ remote: URL) async throws -> URL {
        if let cached = cachedArtworkURL(remote) { return cached }
        guard remote.scheme == "https", let userID else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        let file = try await run { [artworkCache] _ in
            try await artworkCache.imageURL(for: remote, scope: String(userID))
        }
        try Task.checkCancellation()
        guard revision == generation else { throw CancellationError() }
        PerformanceDiagnostics.event("ArtworkReady"); onArtworkChange?([remote])
        return file
    }

    private struct Summary: Codable, Sendable {
        let playlists: [NeteaseMusicPlaylist]
        let liked: Set<Int64>
        let times: [Int64: Date]
        let favoritesPreview: NeteasePlaylistDetail?
        var hasCompleteLikes: Bool?
        var individuallyKnownLikes: Set<Int64>?
    }
    private func summarySnapshot() -> Summary {
        let favorites = playlists.first(where: \.isFavorites).flatMap { details[$0.id] }.map(Self.firstPage)
        return Summary(playlists: playlists, liked: confirmedLikes, times: confirmedLikeDates, favoritesPreview: favorites,
                       hasCompleteLikes: hasCompleteLikes, individuallyKnownLikes: individuallyKnownLikes)
    }
    private func saveSummary() {
        save(summarySnapshot(), key: "library")
    }
    private func save<Value: Encodable & Sendable>(_ value: Value, key: String) {
        guard let userID else { return }
        cacheWriter.save(value, scope: String(userID), key: key) { [weak self] error in
            self?.error = "缓存保存失败：\(error.localizedDescription)"
            self?.onChange?()
        }
    }

    func waitForCacheWrites() async { await cacheWriter.flush() }
}

extension NeteaseMusicStore {
    func prepareEditingTracks(_ id: Int64) async throws {
        try await restorePlaylist(id: id)
        if details[id]?.trackIDs == nil {
            guard await load(id: id, mode: .refresh), details[id]?.trackIDs != nil else {
                throw PlaylistWriteFailure.message("请联网载入一次歌单后再编辑。")
            }
        }
    }

    func confirmedEditingOrder(_ id: Int64) async throws -> [Int64] {
        guard let owner = userID else { throw NeteaseAccountError.authenticationRequired }
        let revision = generation
        let existing = details[id]
        let detail = try await run { [client] credential in
            try await client.detail(id: id, credential: credential,
                trackLimit: max(existing?.nextOffset ?? 0, NeteasePlaylistDetail.initialPageSize),
                prefetched: existing?.songs ?? [])
        }
        guard revision == generation, !Task.isCancelled else { throw CancellationError() }
        guard detail.playlist.id == id, detail.playlist.isManageable(by: owner),
              let ids = detail.trackIDs, ids.count == detail.playlist.trackCount else {
            throw PlaylistWriteFailure.message("无法确认歌单的编辑权限或完整曲序，请刷新后再试。")
        }
        apply(detail)
        onChange?()
        return ids
    }

    func fullTrackIDs(_ id: Int64) -> [Int64]? { details[id]?.trackIDs }

    func createAccountPlaylist(name: String, isPublic: Bool, creatorName: String) async throws -> Int64 {
        guard let owner = userID else { throw NeteaseAccountError.authenticationRequired }
        guard !isOffline else { throw PlaylistWriteFailure.message("新建网易云歌单需要联网。") }
        let revision = generation
        let id: Int64
        do {
            id = try await run { [client] in try await client.createPlaylist(name: name, isPublic: isPublic, credential: $0) }
        } catch {
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            switch error {
            case NeteaseAccountError.http(500...599), NeteaseAccountError.http(408),
                 NeteaseAccountError.network, NeteaseAccountError.invalidResponse, is URLError, is DecodingError:
                _ = await refreshPlaylists(userID: owner, revision: revision)
                guard generation == revision, !Task.isCancelled else { throw CancellationError() }
                throw PlaylistWriteFailure.creationUnconfirmed
            default: throw error
            }
        }
        guard generation == revision, !Task.isCancelled else { throw CancellationError() }
        let item = NeteaseMusicPlaylist(id: id, title: name, creator: creatorName, creatorID: owner,
            artworkURL: nil, trackCount: 0, isFavorites: false, createTime: Date(),
            privacy: isPublic ? 0 : 10, specialType: 0)
        listWriteRevision = UUID()
        playlists.removeAll { $0.id == id }
        playlists.insert(item, at: 0)
        apply(.init(playlist: item, songs: [], addedTimes: [:], trackIDs: [], loadedTrackCount: 0))
        saveSummary()
        onChange?()
        return id
    }

    func changeAccountPlaylist(_ id: Int64, change: NeteasePlaylistChange) async throws {
        guard let owner = userID, playlists.contains(where: { $0.id == id && $0.isManageable(by: owner) }) else {
            throw NeteaseAccountError.authenticationRequired
        }
        guard !isOffline else { throw PlaylistWriteFailure.message("这项歌单修改需要联网。") }
        let revision = generation
        guard writingPlaylistIDs.insert(id).inserted else { throw PlaylistWriteFailure.message("这张歌单正在保存，请稍后重试。") }
        defer { if revision == generation { writingPlaylistIDs.remove(id) } }
        if let pending = detailTasks[id] { _ = await pending.value }
        guard revision == generation, !Task.isCancelled else { throw CancellationError() }
        do {
            let detail = try await run { [client] in try await client.write(change, id: id, owner: owner, credential: $0) }
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            if let detail {
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = detail.playlist }
                apply(detail)
                detailDates[id] = Date()
            } else {
                let readVersion = listWriteRevision
                let lists = try await run { [client] in try await client.playlists(userID: owner, credential: $0) }
                guard generation == revision, !Task.isCancelled else { throw CancellationError() }
                guard !lists.contains(where: { $0.id == id }) else { throw PlaylistWriteFailure.message("网易云尚未确认删除。") }
                if listWriteRevision == readVersion { playlists = lists }
                else { playlists.removeAll { $0.id == id } }
                details[id] = nil
                playlistTracks[id] = nil
                morePlaylistIDs.remove(id)
            }
            listWriteRevision = UUID()
            saveSummary()
            onChange?()
        } catch {
            guard revision == generation, !Task.isCancelled else { throw CancellationError() }
            if let fresh = try? await run({ [client] in try await client.detail(id: id, credential: $0, trackLimit: 100) }),
               generation == revision {
                apply(fresh)
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = fresh.playlist }
                listWriteRevision = UUID()
                saveSummary()
                onChange?()
            }
            throw error
        }
    }

    func recordPlaybackStart(ownerID: String, songID: Int64, sourceID: Int64?) {
        guard !isOffline, songID > 0, let userID, String(userID) == ownerID, let credential else { return }
        enqueuePlaybackReport(ownerID: ownerID, credential: credential) { [client] activeCredential in
            try await client.reportPlaybackStart(songID: songID, sourceID: sourceID, credential: activeCredential)
        }
    }

    func recordPlaybackDuration(ownerID: String, songID: Int64, sourceID: Int64?, seconds: Int) {
        guard !isOffline, songID > 0, seconds > 0, let userID, String(userID) == ownerID, let credential else { return }
        let overWiFi = !isCellular
        enqueuePlaybackReport(ownerID: ownerID, credential: credential) { [client] activeCredential in
            try await client.reportPlaybackDuration(songID: songID, sourceID: sourceID, seconds: seconds, wifi: overWiFi, credential: activeCredential)
        }
    }

    private func enqueuePlaybackReport(ownerID: String,
                                       credential: NeteaseCredential,
                                       operation: @escaping @Sendable (NeteaseCredential) async throws -> Void) {
        let revision = generation
        let previous = playbackReportChain
        let task = sessionScope.task { [self] in
            await previous?.value
            guard !Task.isCancelled, generation == revision, !isOffline,
                  userID.map(String.init) == ownerID, self.credential == credential else { return }
            do {
                try await operation(credential)
            } catch {
                AppLogger.failure(AppLogger.playback, "netease.playback.report", error: error)
            }
        }
        playbackReportChain = task
    }
}
