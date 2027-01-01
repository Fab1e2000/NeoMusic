import Foundation
import Observation
import Network

@MainActor @Observable
final class NeteaseMusicStore {
    private(set) var userID: Int64?
    var playlists: [NeteaseMusicPlaylist] = []
    private(set) var songs: [Int64: NeteaseMusicSong] = [:]
    var playlistTracks: [Int64: [Int64]] = [:]
    private(set) var likedSongRevision = 0
    private(set) var likedIDs: Set<Int64> = []
    private(set) var likedAt: [Int64: Date] = [:]
    private(set) var hasCompleteLikes = false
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
    var morePlaylistIDs: Set<Int64> = []
    var wifiQuality: NeteaseMusicQuality = .lossless {
        didSet {
            defaults.set(wifiQuality.rawValue, forKey: AppDefaultsKey.neteaseWiFiQuality)
            if !isCellular, wifiQuality != oldValue {
                invalidateAccompanimentProbes()
                onQualityChange?()
            }
        }
    }
    var cellularQuality: NeteaseMusicQuality = .high {
        didSet {
            defaults.set(cellularQuality.rawValue, forKey: AppDefaultsKey.neteaseCellularQuality)
            if isCellular, cellularQuality != oldValue {
                invalidateAccompanimentProbes()
                onQualityChange?()
            }
        }
    }
    private(set) var isOffline = false
    private(set) var isCellular = false
    var isImmediateCellular = false
    var playbackQuality: NeteaseMusicQuality { isCellular ? cellularQuality : wifiQuality }
    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onPlaylistTracksRemoved: ((Int64, Int64, Set<Int64>) -> Void)?
    @ObservationIgnored var onArtworkChange: ((Set<URL>) -> Void)?
    var sessionRevision: UUID { generation }
    @ObservationIgnored var onSessionInvalidated: (() -> Void)?
    @ObservationIgnored var onQualityChange: (() -> Void)?
    @ObservationIgnored var onNetworkQualityChange: (() -> Void)?
    @ObservationIgnored let client: NeteaseMusicClient
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: URL
    @ObservationIgnored let autoMixFiles: NeteaseAutoMixFiles
    let streamCache: OnlineAudioCacheStore
    @ObservationIgnored let pages: NeteasePageCache
    @ObservationIgnored let playbackReports: NeteasePlaybackReportStore
    @ObservationIgnored let artworkLoader: ScopedArtworkLoader
    @ObservationIgnored let cacheWriter: KeyedPageCacheWriter
    var artworkCache: NeteaseArtworkCache { artworkLoader.cache }
    @ObservationIgnored var credential: NeteaseCredential?
    @ObservationIgnored let sessionScope = NeteaseSessionScope()
    var generation: UUID { sessionScope.revision }
    @ObservationIgnored private var restored = false
    @ObservationIgnored var details: [Int64: NeteasePlaylistDetail] = [:]
    @ObservationIgnored private var restoredPlaylists: Set<Int64> = []
    @ObservationIgnored var detailDates: [Int64: Date] = [:]
    @ObservationIgnored private var failedLoads: [Int64: LoadMode] = [:]
    @ObservationIgnored private var refreshedAt: Date?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshIsForced = false
    @ObservationIgnored var listWriteRevision = UUID()
    @ObservationIgnored var writingPlaylistIDs: Set<Int64> = []
    @ObservationIgnored var detailTasks: [Int64: Task<Bool, Never>] = [:]
    @ObservationIgnored var detailTaskModes: [Int64: LoadMode] = [:]
    struct AccompanimentCacheKey: Hashable, Sendable {
        let songID: Int64
        let quality: NeteaseMusicQuality
    }

    enum AccompanimentProbeResult: Sendable {
        case available(NeteaseMusicStream)
        case unavailable
    }

    @MainActor
    final class AccompanimentProbeInFlight {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<NeteaseMusicStream?, Error>] = [:]
        private(set) var isCompleted = false

        func finish(_ result: Result<NeteaseMusicStream?, Error>) {
            guard !isCompleted else { return }
            isCompleted = true
            let pending = waiters.values
            waiters.removeAll()
            for continuation in pending {
                continuation.resume(with: result)
            }
        }

        @discardableResult
        func cancelWaiter(_ id: UUID) -> Bool {
            guard let continuation = waiters.removeValue(forKey: id) else { return false }
            continuation.resume(throwing: CancellationError())
            if waiters.isEmpty, !isCompleted {
                isCompleted = true
                task?.cancel()
                return true
            }
            return false
        }

        func cancelAll(with error: Error = CancellationError()) {
            guard !isCompleted else { return }
            isCompleted = true
            task?.cancel()
            let pending = waiters.values
            waiters.removeAll()
            for continuation in pending {
                continuation.resume(throwing: error)
            }
        }
    }

    enum AccompanimentProbeInvalidationError: Error {
        case qualityChanged
    }

    @ObservationIgnored var lyricCache: [Int64: NeteaseMusicLyrics] = [:]
    @ObservationIgnored var accompanimentCache: [Int64: AccompanimentProbeResult] = [:]
    @ObservationIgnored var accompanimentProbeTasks: [AccompanimentCacheKey: AccompanimentProbeInFlight] = [:]
    // Rollback point for new sessions. Queued events keep their original format.
    static let usesDesktopReports = true
    @ObservationIgnored var playbackRetryTask: Task<Void, Never>?
    @ObservationIgnored var playbackReportChain: Task<Void, Never>?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var nonCellularMonitor: NWPathMonitor?
    @ObservationIgnored let networkTypeDebounce: Duration
    @ObservationIgnored var hasResolvedInitialNetworkType = false
    @ObservationIgnored var pendingNetworkTypeTask: Task<Void, Never>?
    @ObservationIgnored var pendingNetworkIsCellular: Bool?

    init(client: NeteaseMusicClient = NeteaseMusicClient(), directory: URL? = nil, defaults: UserDefaults = .standard,
         artworkSession: URLSession? = nil, artworkCache: NeteaseArtworkCache? = nil,
         networkTypeDebounce: Duration = .seconds(3)) {
        self.client = client; self.defaults = defaults; self.networkTypeDebounce = networkTypeDebounce
        let hasCustomDirectory = directory != nil
        let directory = directory ?? AppStoragePaths.neteaseMusicCache
        self.directory = directory
        pages = NeteasePageCache(directory: directory)
        let reportsDirectory = directory.appendingPathComponent("PlaybackReports", isDirectory: true)
        playbackReports = NeteasePlaybackReportStore(directory: self.directory == AppStoragePaths.neteaseMusicCache ? AppStoragePaths.neteasePlaybackReports : reportsDirectory)
        autoMixFiles = NeteaseAutoMixFiles(directory: directory.appendingPathComponent("AutoMix", isDirectory: true))
        streamCache = OnlineAudioCacheStore(directory: directory.appendingPathComponent("StreamCache", isDirectory: true), defaults: defaults)
        let artwork = artworkCache ?? ((artworkSession != nil || hasCustomDirectory) ? NeteaseArtworkCache(directory: directory.appendingPathComponent("Artwork"), session: artworkSession) : .shared)
        artworkLoader = ScopedArtworkLoader(cache: artwork, session: sessionScope)
        cacheWriter = KeyedPageCacheWriter(cache: pages, session: sessionScope)
        wifiQuality = NeteaseMusicQuality(rawValue: defaults.string(forKey: AppDefaultsKey.neteaseWiFiQuality) ?? "") ?? .lossless
        cellularQuality = NeteaseMusicQuality(rawValue: defaults.string(forKey: AppDefaultsKey.neteaseCellularQuality) ?? "") ?? .high
        monitor.pathUpdateHandler = { [weak self] path in
            let classification = Self.classifyNetworkPath(
                status: path.status,
                interfaceTypes: path.availableInterfaces.map(\.type),
                usesWiFiOrWiredFallback: path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet),
                usesCellularFallback: path.usesInterfaceType(.cellular)
            )
            Task { @MainActor [weak self] in
                self?.applyMonitoredNetworkPath(isOffline: classification.isOffline, isCellular: classification.isCellular)
            }
        }
        monitor.start(queue: DispatchQueue(label: "NeoMusic.NetworkQuality"))
        artworkLoader.scope = { [weak self] in self?.userID.map(String.init) }
        artworkLoader.isReady = { [weak self] in self?.restored == true }
        artworkLoader.onChange = { [weak self] in self?.onArtworkChange?($0) }
    }

    deinit {
        pendingNetworkTypeTask?.cancel()
        monitor.cancel()
        nonCellularMonitor?.cancel()
    }

    func activate(_ session: NeteaseSavedSession?, refresh: Bool = true, preservePriorOwnerDiskState: Bool = false) async {
        guard !Task.isCancelled else { return }
        guard let session else { await invalidate(preserveDiskState: preservePriorOwnerDiskState); return }
        if !restored || userID != session.profile.userID || credential != session.credential {
            let preserveOwner = (preservePriorOwnerDiskState || userID == session.profile.userID) ? userID : nil
            let revision = await resetSession(preserveDiskOwner: preserveOwner)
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
            _ = playbackReports.loadForFlush(ownerID: session.profile.userID, promoteDraft: true)
            flushPendingPlaybackReports()
        }
        if refresh { await self.refresh() }
    }

    func updateOfflineStatus(_ offline: Bool) {
        guard isOffline != offline else { return }
        let cameOnline = isOffline && !offline
        isOffline = offline
        AppLogger.network.notice("network.state offline=\(offline) cellular=\(self.isCellular)")
        onChange?()
        if cameOnline { flushPendingPlaybackReports() }
    }

    func updateNetworkType(isCellular cellular: Bool) {
        pendingNetworkTypeTask?.cancel()
        pendingNetworkTypeTask = nil
        pendingNetworkIsCellular = nil
        hasResolvedInitialNetworkType = true
        isImmediateCellular = cellular
        guard isCellular != cellular else { return }
        let previous = playbackQuality
        isCellular = cellular
        AppLogger.network.notice("network.state offline=\(self.isOffline) cellular=\(cellular)")
        if playbackQuality != previous {
            invalidateAccompanimentProbes()
            onNetworkQualityChange?()
        }
    }

    nonisolated static func classifyNetworkPath(
        status: NWPath.Status,
        interfaceTypes: [NWInterface.InterfaceType],
        usesWiFiOrWiredFallback: Bool = false,
        usesCellularFallback: Bool = false
    ) -> (isOffline: Bool, isCellular: Bool?) {
        let offline = status == .unsatisfied
        guard status == .satisfied else { return (offline, nil) }
        if let primaryPhysical = interfaceTypes.first(where: {
            $0 == .wifi || $0 == .wiredEthernet || $0 == .cellular
        }) {
            return (false, primaryPhysical == .cellular)
        }
        if usesWiFiOrWiredFallback { return (false, false) }
        if usesCellularFallback { return (false, true) }
        return (false, nil)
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

    func invalidate(preserveDiskState: Bool = false) async {
        _ = await resetSession(preserveDiskOwner: preserveDiskState ? userID : nil)
    }

    func purgeDiskState(owner: Int64) {
        guard userID != owner else { return }
        autoMixFiles.remove(owner: owner)
        streamCache.remove(owner: owner)
        playbackReports.removeAll(ownerID: owner)
    }

    private func resetSession(preserveDiskOwner: Int64? = nil) async -> UUID {
        let hadSession = restored || userID != nil
        let priorOwner = userID
        autoMixFiles.revoke()
        streamCache.revoke()
        let revision = sessionScope.advance()
        credential = nil; userID = nil; restored = false
        var pending = SessionTaskBag()
        detailTasks.removeAll()
        detailTaskModes.removeAll()
        refreshTask = nil
        refreshIsForced = false
        writingPlaylistIDs.removeAll()
        favoriteTasks.removeAll()
        pendingLikes.removeAll()
        favoriteRevisions.removeAll()
        favoriteWriteRevision = 0
        playbackRetryTask?.cancel()
        playbackRetryTask = nil
        if let reportTask = playbackReportChain {
            pending.insert(reportTask)
            playbackReportChain = nil
        }
        artworkLoader.takePending(into: &pending)
        cacheWriter.takePending(into: &pending)
        if hadSession { onSessionInvalidated?() }
        let drain = sessionScope.cancelAndDrain(pending)
        await drain.value
        if let priorOwner, priorOwner != preserveDiskOwner {
            autoMixFiles.remove(owner: priorOwner)
            streamCache.remove(owner: priorOwner)
            playbackReports.removeAll(ownerID: priorOwner)
        }
        guard generation == revision else { return revision }
        confirmedLikes = []; confirmedLikeDates = [:]; hasCompleteLikes = false; individuallyKnownLikes = []
        playlists = []; songs = [:]; playlistTracks = [:]; likedIDs = []; likedAt = [:]; lyricCache = [:]
        accompanimentCache.removeAll()
        accompanimentProbeTasks.values.forEach { $0.cancelAll() }
        accompanimentProbeTasks.removeAll()
        details = [:]; restoredPlaylists = []; detailDates = [:]; failedLoads = [:]; refreshedAt = nil; morePlaylistIDs = []
        isLoading = false; loadingPlaylists = []; playlistErrors = [:]; error = nil; onChange?()
        return revision
    }

    func run<T: Sendable>(_ operation: @escaping @MainActor (NeteaseCredential) async throws -> T) async throws -> T {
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
        if force {
            AppLogger.library.notice("action.library.refresh force=true")
        }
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

    func refreshPlaylists(userID: Int64, revision: UUID) async -> Bool {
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
        let revision = generation
        guard !Task.isCancelled else { return }
        if let existing = detailTasks[id] {
            let mode = detailTaskModes[id]
            _ = await existing.value
            guard !Task.isCancelled, generation == revision else { return }
            if !force || mode == .refresh { return }
        }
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

    enum LoadMode { case refresh, more, complete }

    func load(id: Int64, mode: LoadMode) async -> Bool {
        guard !writingPlaylistIDs.contains(id), !Task.isCancelled else { return false }
        if let existing = detailTasks[id] { return await existing.value }
        let revision = generation
        detailTaskModes[id] = mode
        let task = sessionScope.task { [self] in
            defer {
                if generation == revision {
                    detailTasks.removeValue(forKey: id)
                    detailTaskModes.removeValue(forKey: id)
                }
            }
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

    func restorePlaylist(id: Int64) async throws {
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

    func apply(_ incoming: NeteasePlaylistDetail, persist: Bool = true, favoriteRead: Int? = nil) {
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
        if detail.songs.isEmpty, !detail.orderedTrackIDs.isEmpty,
           let existing = details[id], !existing.songs.isEmpty {
            let existingByID = Dictionary(existing.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let preservedLimit = max(NeteasePlaylistDetail.initialPageSize, existing.nextOffset)
            let pageIDs = Array(detail.orderedTrackIDs.prefix(min(detail.orderedTrackIDs.count, preservedLimit)))
            let preservedSongs = pageIDs.compactMap { existingByID[$0] }
            if !preservedSongs.isEmpty {
                var addedTimes = existing.addedTimes
                addedTimes.merge(detail.addedTimes) { _, latest in latest }
                let existingLoaded = Set(existing.orderedTrackIDs.prefix(existing.nextOffset))
                let loadedInPage = pageIDs.filter { existingByID[$0] != nil || existingLoaded.contains($0) }.count
                let loadedCount = loadedInPage == pageIDs.count
                    ? max(detail.nextOffset, pageIDs.count)
                    : max(detail.nextOffset, min(loadedInPage, max(0, detail.initialPageCount - 1)))
                detail = NeteasePlaylistDetail(
                    playlist: detail.playlist,
                    songs: preservedSongs,
                    addedTimes: addedTimes,
                    trackIDs: detail.orderedTrackIDs,
                    loadedTrackCount: loadedCount
                )
            }
        }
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
        if let existing = playlists.first(where: { $0.id == id }),
           existing.creatorID == userID || existing.isFavorites {
            return
        }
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
        if let failure {
            let value = try await run { [client] in try await client.playlists(userID: userID, credential: $0) }
            guard generation == revision, !Task.isCancelled else { throw CancellationError() }
            let confirmed = value.first { $0.id == id && $0.isSubscribed == true }
            guard (confirmed != nil) == subscribed else { throw failure }
            applyPlaylistSubscriptionUpdate(id: id, subscribed: subscribed, fetched: value, confirmed: confirmed, readVersion: readVersion)
            return
        }
        let fetched = try? await run { [client] in try await client.playlists(userID: userID, credential: $0) }
        guard generation == revision, !Task.isCancelled else { return }
        let confirmed = fetched?.first { $0.id == id && $0.isSubscribed == true }
        applyPlaylistSubscriptionUpdate(id: id, subscribed: subscribed, fetched: fetched, confirmed: confirmed, readVersion: readVersion)
        AppLogger.library.notice("action.playlist.subscribe.ok playlist_id=\(id) subscribed=\(subscribed)")
    }

    private func applyPlaylistSubscriptionUpdate(id: Int64, subscribed: Bool, fetched: [NeteaseMusicPlaylist]?,
                                                 confirmed: NeteaseMusicPlaylist?, readVersion: UUID) {
        if subscribed {
            if let fetched, confirmed != nil, listWriteRevision == readVersion {
                playlists = fetched
            } else if let confirmed {
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index] = confirmed }
                else { playlists.append(confirmed) }
            } else if let index = playlists.firstIndex(where: { $0.id == id }) {
                let existing = playlists[index]
                if existing.creatorID != userID && !existing.isFavorites {
                    playlists[index].isSubscribed = true
                }
            } else if var cached = details[id]?.playlist {
                if cached.creatorID != userID && !cached.isFavorites {
                    cached.isSubscribed = true
                }
                playlists.append(cached)
            }
        } else {
            if let fetched, confirmed == nil, listWriteRevision == readVersion {
                playlists = fetched
            } else {
                playlists.removeAll { $0.id == id && $0.isSubscribed == true }
            }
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

    func cacheKnownSong(_ song: NeteaseMusicSong) {
        guard song.id > 0 else { return }
        if let existing = songs[song.id], !existing.unavailable, song.unavailable { return }
        if songs[song.id] == nil || (songs[song.id]?.artworkURL == nil && song.artworkURL != nil) {
            songs[song.id] = song
        }
    }

    func setLiked(songID: Int64, liked: Bool, song: NeteaseMusicSong? = nil) async throws {
        try Task.checkCancellation()
        guard let userID, restored else { throw NeteaseAccountError.authenticationRequired }
        if let song, song.id == songID { cacheKnownSong(song) }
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
                if latest, !edit.liked, let playlist = playlists.first(where: \.isFavorites) {
                    onPlaylistTracksRemoved?(userID, playlist.id, [songID])
                }
                AppLogger.library.notice("action.favorite.ok song_id=\(songID) liked=\(liked)")
            } else {
                publishFavorites()
                if let failure { AppLogger.failure(AppLogger.library, "action.favorite.fail", error: failure) }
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

    private static func shouldFallbackFavoriteToPlaylistWrite(after error: Error) -> Bool {
        if case .server(let code) = error as? NeteaseAccountError { return code != -460 }
        if let webError = error as? NeteaseWebResponseError { return webError.code != -460 }
        return false
    }

    private func writeFavorite(_ edit: FavoriteEdit, owner: Int64) async throws {
        let favorites = playlists.first(where: \.isFavorites)
        if let favorites { try await restorePlaylist(id: favorites.id) }
        do {
            try await run { [client] in try await client.setLiked(id: edit.songID, liked: edit.liked, credential: $0) }
        } catch {
            let writeError = error
            guard !Task.isCancelled else { throw writeError }
            var finalError: Error = writeError
            var succeeded = false
            if let favorites, Self.shouldFallbackFavoriteToPlaylistWrite(after: writeError) {
                AppLogger.library.notice("action.favorite.fallback song_id=\(edit.songID) playlist_id=\(favorites.id)")
                do {
                    try await run { [client] in
                        try await client.setLikedInPlaylist(playlistID: favorites.id, songID: edit.songID, liked: edit.liked, credential: $0)
                    }
                    succeeded = true
                } catch {
                    if case NeteaseAccountError.authenticationRequired = error { throw error }
                    finalError = error
                }
            }
            if !succeeded {
                guard !Task.isCancelled, NeteaseAccountError.shouldReconcileWrite(after: finalError),
                      let ids = try? await run({ [client] in try await client.likedIDs(userID: owner, credential: $0) }),
                      ids.contains(edit.songID) == edit.liked else { throw writeError }
            }
        }
        if edit.liked, songs[edit.songID]?.unavailable != false {
            if let resolved = try? await run({ [client] in try await client.songs(ids: [edit.songID], credential: $0) }) {
                for song in resolved where (!song.unavailable || songs[song.id] == nil) && songs[song.id] != song {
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
        var unfetchedAdded = Set<Int64>()
        let existing = Dictionary(detail.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for edit in edits.sorted(by: { $0.revision < $1.revision }) {
            let id = edit.songID
            times[id] = edit.date
            if edit.liked {
                let wasPresent = order.contains(id)
                if !wasPresent {
                    let date = (edit.date ?? .distantPast).timeIntervalSinceReferenceDate
                    let index = order.firstIndex { (times[$0] ?? .distantPast).timeIntervalSinceReferenceDate <= date } ?? order.endIndex
                    order.insert(id, at: index)
                }
                if existing[id] != nil || songs[id] != nil {
                    loaded.insert(id)
                    fetched.insert(id)
                    unfetchedAdded.remove(id)
                } else if !wasPresent {
                    unfetchedAdded.insert(id)
                }
            } else {
                order.removeAll { $0 == id }
                loaded.remove(id)
                fetched.remove(id)
                unfetchedAdded.remove(id)
            }
        }
        let values = order.compactMap { loaded.contains($0) ? (existing[$0] ?? songs[$0]) : nil }
        let leadingPrefix = order.prefix { fetched.contains($0) || unfetchedAdded.contains($0) }
        let loadedCount = leadingPrefix.filter { fetched.contains($0) }.count
        return NeteasePlaylistDetail(playlist: detail.playlist, songs: values, addedTimes: times,
                                     trackIDs: order, loadedTrackCount: loadedCount)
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
    func saveSummary() {
        save(summarySnapshot(), key: "library")
    }
    func save<Value: Encodable & Sendable>(_ value: Value, key: String) {
        guard let userID else { return }
        cacheWriter.save(value, scope: String(userID), key: key) { [weak self] error in
            self?.error = "缓存保存失败：\(error.localizedDescription)"
            self?.onChange?()
        }
    }

    func waitForCacheWrites() async { await cacheWriter.flush() }
}
