import SwiftUI

@MainActor
protocol RemotePlaybackResourceProviding {
    var supportsSingAlong: Bool { get }
    func resolveOfflineResource(for songID: String) -> PlaybackResource?
    func resolveOnlineResource(for songID: String) async throws -> PlaybackResource
    func probeSingAlongAvailability(for songID: String) async -> Bool?
    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource?
}

@MainActor
protocol LocalLibraryRuntimeObserving: AnyObject {
    func localLibraryDidRestoreState()
    func localLibraryDidPublishLocalSongs()
}

extension LocalLibraryRuntimeObserving {
    func localLibraryDidRestoreState() {}
    func localLibraryDidPublishLocalSongs() {}
}

@MainActor
private struct LocalLibraryPlaybackResourceResolver: PlaybackResourceResolving {
    weak var runtime: LocalLibraryRuntime?

    var usesSynchronousLocalResolution: Bool { false }

    var supportsSingAlong: Bool {
        guard let runtime else { return false }
        return runtime.singAlongOverride != nil || runtime.remoteResourceProvider?.supportsSingAlong == true
    }

    func synchronousLocalURL(for songID: String) -> URL? { nil }

    func resolveResource(for songID: String) async throws -> PlaybackResource {
        guard let runtime else { throw CocoaError(.fileReadNoSuchFile) }
        if let backing = runtime.offlineBacking.backing(for: songID),
           let url = runtime.offlineBacking.audioURL(for: songID, root: runtime.root) {
            return PlaybackResource(url: url, quality: backing.qualityRawValue, isDownloaded: true)
        }
        if let offline = runtime.remoteResourceProvider?.resolveOfflineResource(for: songID) {
            return offline
        }
        if OnlineSongIdentity.hasReservedPrefix(songID) {
            guard let remote = runtime.remoteResourceProvider else {
                throw URLError(.userAuthenticationRequired)
            }
            return try await remote.resolveOnlineResource(for: songID)
        }
        guard !runtime.hasScanFailure(for: songID) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        let url = runtime.root.appending(path: songID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return PlaybackResource(url: url)
    }

    func probeSingAlongAvailability(for songID: String) async -> Bool? {
        guard let runtime else { return nil }
        if let override = runtime.singAlongOverride {
            return await override.probeSingAlongAvailability(for: songID)
        }
        return await runtime.remoteResourceProvider?.probeSingAlongAvailability(for: songID)
    }

    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
        guard let runtime else { return nil }
        if let override = runtime.singAlongOverride {
            return try await override.resolveSingAlongResource(for: songID, initialVocalLevel: initialVocalLevel)
        }
        return try await runtime.remoteResourceProvider?.resolveSingAlongResource(
            for: songID,
            initialVocalLevel: initialVocalLevel
        )
    }
}

@MainActor @Observable
final class LocalLibraryRuntime {
    private(set) var isScanning = false
    private(set) var status: String?
    private var acknowledgedStatus: String?
    /// The status still to be shown. Rescans that report the same text don't ask again until relaunch.
    var pendingStatus: String? { status == acknowledgedStatus ? nil : status }

    func acknowledgeStatus() { acknowledgedStatus = status }
    private(set) var hasRestoredPlayback = false
    @ObservationIgnored private(set) var remoteResourceProvider: (any RemotePlaybackResourceProviding)?
    @ObservationIgnored private(set) var singAlongOverride: (any RemotePlaybackResourceProviding)?
    @ObservationIgnored private var downloadQueries: (any ManagedDownloadQuerying)?
    @ObservationIgnored private var observers: [WeakRuntimeObserver] = []

    private struct WeakRuntimeObserver {
        let id: ObjectIdentifier
        weak var value: (any LocalLibraryRuntimeObserving)?
    }

    func addObserver(_ observer: any LocalLibraryRuntimeObserving) {
        let id = ObjectIdentifier(observer)
        observers.removeAll { $0.value == nil || $0.id == id }
        observers.append(WeakRuntimeObserver(id: id, value: observer))
    }

    func removeObserver(_ observer: any LocalLibraryRuntimeObserving) {
        let id = ObjectIdentifier(observer)
        observers.removeAll { $0.value == nil || $0.id == id }
    }

    private func notifyLibraryRestored() {
        observers.removeAll { $0.value == nil }
        for box in observers { box.value?.localLibraryDidRestoreState() }
    }

    private func notifyLibraryPublished() {
        observers.removeAll { $0.value == nil }
        for box in observers { box.value?.localLibraryDidPublishLocalSongs() }
    }

    func hasScanFailure(for songID: String) -> Bool {
        failedIDs.contains(songID)
    }

    /// Atomically binds managed-download queries and remote/offline/sing-along playback resources.
    /// Order-independent with respect to `restoreCachedState()`: the player always uses a single
    /// unified `PlaybackResourceResolving` pipeline backed by this runtime.
    func configureServices(
        downloads: (any ManagedDownloadQuerying)?,
        remoteResources: (any RemotePlaybackResourceProviding)?
    ) {
        downloadQueries = downloads
        remoteResourceProvider = remoteResources
        if hasRestoredPlayback || player.hasCurrent {
            player.probeCurrentTrackSingAlongAvailabilityIfNeeded()
        }
    }

    func configureSingAlongOverride(_ provider: (any RemotePlaybackResourceProviding)?) {
        singAlongOverride = provider
        if hasRestoredPlayback || player.hasCurrent {
            player.probeCurrentTrackSingAlongAvailabilityIfNeeded()
        }
    }

    private func configurePlayer() {
        player.configurePlayback(
            resourceResolver: LocalLibraryPlaybackResourceResolver(runtime: self),
            persistenceURL: store.appending(path: "playback.json")
        )
    }
    private(set) var isInitialLibraryReady = false
    private(set) var isInitialPresentationReady = false
    private(set) var isInitialPlaybackReady = false
    private var refreshPending = false
    @ObservationIgnored private var initialRefreshWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var pendingImports: Set<String> = []
    @ObservationIgnored private var importArtwork: [String: Data] = [:]
    @ObservationIgnored private var importCompletions: [String: () -> Void] = [:]
    private var cacheWarning: String?
    private var hasRestoredTrackCache = false
    private var hasRestoredPlaylists = false
    private var hasCompletedDiskRefresh = false
    private let scanner = LocalMusicScanner()
    private let cache: LocalLibraryTrackCache
    let root: URL
    private let store: URL
    private let documents: URL
    private var trackIndexURL: URL { store.appending(path: "tracks.sqlite") }
    private var artworkDirectory: URL { LocalLibraryTrackCache.artworkDirectory(for: trackIndexURL) }
    private var failedIDs: Set<String> = []
    private let songLibrary: SongLibrary
    private let playlistLibrary: PlaylistLibrary
    private let player: NowPlayingModel
    let offlineBacking: OfflineBackingRegistry
    private let pinnedAlbums: LibrarySelectionSet
    private let deletedAlbums: LibrarySelectionSet
    let defaults: UserDefaults
    @ObservationIgnored private let onLocalSongsApplied: @MainActor ([LibrarySongItem]) -> Void
    private var cachedTracks: [LocalTrack] = []
    private var removalRevision: UInt64 = 0
    private var removedPathRevisions: [String: UInt64] = [:]

    init(documents: URL = .documentsDirectory,
         store: URL = AppStoragePaths.library,
         songLibrary: SongLibrary, playlistLibrary: PlaylistLibrary, player: NowPlayingModel,
         offlineBacking: OfflineBackingRegistry = OfflineBackingRegistry(),
         pinnedAlbums: LibrarySelectionSet,
         deletedAlbums: LibrarySelectionSet, defaults: UserDefaults = .standard,
         backdropPreparer: AlbumArtworkBackdropPreparer = .shared,
         beforeCacheWrite: (@Sendable () async -> Void)? = nil,
         onLocalSongsApplied: @escaping @MainActor ([LibrarySongItem]) -> Void) {
        self.songLibrary = songLibrary
        self.playlistLibrary = playlistLibrary
        self.player = player
        self.offlineBacking = offlineBacking
        self.pinnedAlbums = pinnedAlbums
        self.deletedAlbums = deletedAlbums
        self.defaults = defaults
        self.cache = LocalLibraryTrackCache(backdropPreparer: backdropPreparer, beforeWrite: beforeCacheWrite)
        self.onLocalSongsApplied = onLocalSongsApplied
        self.documents = documents
        self.root = AppStoragePaths.musicDirectory(in: documents)
        self.store = store
    }

    var localSongs: [LibrarySongItem] {
        let hidden = deletedAlbums.ids
        guard !hidden.isEmpty else { return songLibrary.songs }
        return songLibrary.songs.filter { !hidden.contains($0.albumID) }
    }

    var allSongs: [LibrarySongItem] {
        let hidden = deletedAlbums.ids
        guard !hidden.isEmpty else { return songLibrary.allSongs }
        return songLibrary.allSongs.filter { $0.isOnline || !hidden.contains($0.albumID) }
    }

    private func localSongLookup() -> @MainActor (String) -> LibrarySongItem? {
        if deletedAlbums.ids.isEmpty { return songLibrary.localSong(id:) }
        return PlaylistLibrary.firstSongLookup(localSongs)
    }

    func visibleSong(id: String) -> LibrarySongItem? {
        guard !failedIDs.contains(id) else { return nil }
        return songLibrary.firstVisibleSong(id: id, excludingAlbums: deletedAlbums.ids)
    }

    static func setFlag(_ id: String, value: Bool, key: String, defaults: UserDefaults = .standard) {
        var ids = Set(defaults.stringArray(forKey: key) ?? [])
        if value { ids.insert(id) } else { ids.remove(id) }
        defaults.set(Array(ids), forKey: key)
    }

    func restoreCachedState() async {
        guard !isScanning else { return }
        isScanning = true
        defer {
            isScanning = false
            if refreshPending { Task { await self.refresh() } }
            else if !pendingImports.isEmpty { Task { await self.importPendingFiles() } }
            else { removedPathRevisions.removeAll() }
        }
        do {
            try await cache.prepare(documents: documents, store: store)
            try await restoreSavedState()
        } catch is CancellationError {
        } catch {
            AppLogger.failure(AppLogger.library, "library.startup.restore", error: error)
            status = "读取资料库失败：\(error.localizedDescription)"
            isInitialLibraryReady = true
        }
    }

    func completeInitialPresentation() {
        isInitialPresentationReady = true
        PerformanceDiagnostics.event("LibraryContentPresented")
    }

    @discardableResult
    func completePureLocalPlaybackRestorationIfPossible(songs catalog: @autoclosure () -> [LibrarySongItem]) -> Bool {
        guard hasRestoredPlayback || player.hasCurrent, !isInitialPlaybackReady else { return false }
        let hasOnlineQueueItems = player.occurrences.contains { $0.song.isOnline }
        guard !hasOnlineQueueItems else { return false }
        let songs = catalog()
        let scanFailures = failedIDs
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            player.reconcileAvailability(songs: songs.lazy.filter { !scanFailures.contains($0.id) })
        }
        return true
    }

    func completeInitialPlaybackRestoration(ownerID: String?, songs catalog: @autoclosure () -> [LibrarySongItem]) {
        guard hasRestoredPlayback || player.hasCurrent, !isInitialPlaybackReady else { return }
        let songs = catalog()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            playlistLibrary.restoreOnlineIdentity(ownerID: ownerID)
            player.restoreOnlineIdentity(ownerID: ownerID)
            playlistLibrary.reconcileOnlineSongs(songs)
            let scanFailures = failedIDs
            player.reconcileAvailability(songs: songs.lazy.filter { !scanFailures.contains($0.id) })
            isInitialPlaybackReady = true
        }
        PerformanceDiagnostics.event("InitialPlaybackReady")
        PerformanceDiagnostics.restoration("player.ready current=\(player.hasCurrent) count=\(player.occurrences.count) signedIn=\(ownerID != nil)")
    }

    func refreshForInitialPresentation() async {
        guard !Task.isCancelled else { return }
        guard isScanning else {
            await refresh()
            return
        }
        let id = UUID()
        let (finished, completion) = AsyncStream<Void>.makeStream()
        initialRefreshWaiters[id] = completion
        defer { initialRefreshWaiters[id] = nil }
        refreshPending = true
        for await _ in finished {}
    }

    func refresh() async {
        guard !isScanning else { refreshPending = true; return }
        isScanning = true
        defer {
            isScanning = false
            if Task.isCancelled {
                if !initialRefreshWaiters.isEmpty { refreshPending = true }
            } else {
                let waiters = initialRefreshWaiters.values
                initialRefreshWaiters.removeAll()
                for waiter in waiters { waiter.finish() }
            }
            if refreshPending {
                Task {
                    if refreshPending { await refresh() }
                }
            } else if !pendingImports.isEmpty {
                Task { await self.importPendingFiles() }
            } else {
                removedPathRevisions.removeAll()
            }
        }
        repeat {
            refreshPending = false
            do {
                try await cache.prepare(documents: documents, store: store)
                try await restoreSavedState()
                playlistLibrary.retryOnlinePreferences()
                try await refreshFromDisk()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                AppLogger.failure(AppLogger.library, "library.refresh.failed", error: error)
                status = "读取资料库失败：\(error.localizedDescription)"
                isInitialLibraryReady = true
            }
        } while refreshPending && !Task.isCancelled
    }

    private func pathsPurgedSince(_ revision: UInt64) -> Set<String> {
        guard removalRevision != revision else { return [] }
        return Set(removedPathRevisions.compactMap { $0.value > revision ? $0.key : nil })
    }

    func purgeRemovedFiles(_ paths: Set<String>, forceCatalogRefresh: Bool = false) {
        guard !paths.isEmpty || forceCatalogRefresh else { return }
        if !paths.isEmpty {
            removalRevision &+= 1
            if isScanning {
                for path in paths { removedPathRevisions[path] = removalRevision }
            }
            for path in paths { importArtwork[path] = nil }
            cachedTracks.removeAll { paths.contains($0.id) }
            failedIDs.subtract(paths)
        }
        let previousCount = songLibrary.songs.count
        songLibrary.removeLocalSongs(ids: paths, forceCatalogRefresh: forceCatalogRefresh)
        if songLibrary.songs.count != previousCount {
            onLocalSongsApplied(localSongs)
        }
    }

    func removeMissingFiles(_ paths: [String]) async {
        for path in paths { pendingImports.insert(path) }
        await importPendingFiles()
    }

    func enqueueImport(_ path: String, fallbackArtwork: Data? = nil, onFinish: @escaping () -> Void) {
        pendingImports.insert(path)
        importArtwork[path] = fallbackArtwork
        importCompletions[path] = onFinish
        if !isScanning { Task { await self.importPendingFiles() } }
    }

    private func importPendingFiles() async {
        guard !isScanning, !pendingImports.isEmpty else { return }
        isScanning = true
        defer {
            isScanning = false
            if refreshPending { Task { await self.refresh() } }
            else { removedPathRevisions.removeAll() }
        }
        repeat {
            let paths = pendingImports
            pendingImports.removeAll()
            let completions = importCompletions
            importCompletions.removeAll()
            let succeeded = await importBatch(paths)
            if succeeded {
                for path in paths where importCompletions[path] == nil { importArtwork[path] = nil }
            }
            for (path, finish) in completions where importCompletions[path] == nil {
                finish()
            }
            if !succeeded {
                // Only a new request warrants a fresh task after cancellation or failure.
                let needsWorker = !pendingImports.isEmpty
                pendingImports.formUnion(paths)
                if needsWorker && !refreshPending { Task { await self.importPendingFiles() } }
                break
            }
        } while !pendingImports.isEmpty && !refreshPending
    }

    private func importBatch(_ paths: Set<String>) async -> Bool {
        let startRevision = removalRevision
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var validPaths = Set<String>()
        var invalidPathIssues: [String] = []
        for path in paths {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("/"),
                  !trimmed.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                invalidPathIssues.append("\(path)：文件路径无效。")
                continue
            }
            let candidate = root.appending(path: trimmed)
            if FileManager.default.fileExists(atPath: candidate.path) {
                let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().pathComponents
                guard resolved.starts(with: canonicalRoot), resolved.count > canonicalRoot.count else {
                    invalidPathIssues.append("\(trimmed)：文件路径不在音乐目录中。")
                    continue
                }
            }
            validPaths.insert(trimmed)
        }
        do {
            try await cache.prepare(documents: documents, store: store)
            try await restoreSavedState()
            let existing = validPaths.map { root.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            let result = existing.isEmpty ? LocalScanResult() : try await scanner.scan(root: root, files: existing, artworkDirectory: artworkDirectory)
            try Task.checkCancellation()
            let purgedBeforeWrite = pathsPurgedSince(startRevision)
            var importedTracks = purgedBeforeWrite.isEmpty ? result.tracks : result.tracks.filter { !purgedBeforeWrite.contains($0.id) }
            for i in importedTracks.indices where importedTracks[i].artworkKey == nil && importedTracks[i].artworkData == nil {
                importedTracks[i].artworkData = importArtwork[importedTracks[i].id]
            }
            let imported = Set(importedTracks.map(\.id))
            let absent = Set(validPaths.filter { !FileManager.default.fileExists(atPath: root.appending(path: $0).path) })
                .union(purgedBeforeWrite)
            if !absent.isEmpty || !imported.isEmpty {
                pruneTombstones(newlyImported: imported, absentOnDisk: absent, previousTracks: cachedTracks)
            }
            let writeRevision = removalRevision
            let merged = cachedTracks.filter { !imported.contains($0.id) && !absent.contains($0.id) } + importedTracks
            var tracks = try await cache.write(merged, to: trackIndexURL) {
                self.pathsPurgedSince(writeRevision)
            }
            let purgedDuringWrite = pathsPurgedSince(writeRevision)
            if !purgedDuringWrite.isEmpty {
                tracks.removeAll { purgedDuringWrite.contains($0.id) }
                pendingImports.formUnion(purgedDuringWrite)
            }
            failedIDs.subtract(imported.union(absent).union(purgedDuringWrite))
            failedIDs.formUnion(result.failures.filter { !purgedBeforeWrite.contains($0) && !purgedDuringWrite.contains($0) })
            if tracks != cachedTracks { apply(tracks) }
            playlistLibrary.reconcileSongs(songForID: localSongLookup(), failedIDs: failedIDs, checkingLocalIDs: validPaths)
            player.reconcileAvailability(songForID: visibleSong(id:))
            let allIssues = invalidPathIssues + result.issues
            if !allIssues.isEmpty { status = allIssues.joined(separator: "\n") }
            return true
        } catch is CancellationError {
            return false
        } catch {
            AppLogger.failure(AppLogger.library, "library.import.failed", error: error)
            status = "读取下载文件失败：\(error.localizedDescription)"
            return false
        }
    }

    private func restoreSavedState() async throws {
        try Task.checkCancellation()
        let interval = PerformanceDiagnostics.begin("LocalCacheRestore")
        defer { PerformanceDiagnostics.end("LocalCacheRestore", interval) }
        if !hasRestoredTrackCache { try await restoreTrackCache() }
        let wasReady = isInitialLibraryReady
        let restoredStores = try await restoreStores()
        if !wasReady {
            isInitialLibraryReady = true
            PerformanceDiagnostics.event("LocalContentReady")
        }
        if !wasReady || restoredStores { notifyLibraryRestored() }
    }

    private func restoreTrackCache() async throws {
        do {
            let startRevision = removalRevision
            if var tracks = try await cache.read(from: trackIndexURL) {
                try Task.checkCancellation()
                let purged = pathsPurgedSince(startRevision)
                if !purged.isEmpty {
                    tracks.removeAll { purged.contains($0.id) }
                    pendingImports.formUnion(purged)
                }
                PerformanceDiagnostics.event("LocalCacheHit")
                apply(tracks)
            } else {
                PerformanceDiagnostics.event("LocalCacheMiss")
                apply([])
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AppLogger.failure(AppLogger.library, "library.cache.rebuild", error: error)
            cacheWarning = "资料库缓存无法读取，已重新扫描：\(error.localizedDescription)"
            apply([])
        }
        hasRestoredTrackCache = true
    }

    private func refreshFromDisk() async throws {
        let startRevision = removalRevision
        let reusable = await cache.reusableTracks(cachedTracks, at: trackIndexURL)
        let result = try await scanner.scan(root: root, previousTracks: reusable, artworkDirectory: artworkDirectory)
        try Task.checkCancellation()
        let purgedBeforeWrite = pathsPurgedSince(startRevision)
        let scannedTracks = purgedBeforeWrite.isEmpty ? result.tracks : result.tracks.filter { !purgedBeforeWrite.contains($0.id) }
        var failed = Set(result.failures)
        if !result.failedDirectoryPaths.isEmpty {
            for track in scannedTracks where result.failedDirectoryPaths.contains(where: { $0.isEmpty || track.id.hasPrefix($0 + "/") }) {
                failed.insert(track.id)
            }
        }
        failed.subtract(purgedBeforeWrite)
        let previouslyPublished = cachedTracks
        let previousFailed = failedIDs
        let writeRevision = removalRevision
        var tracks = try await cache.write(scannedTracks, to: trackIndexURL) {
            self.pathsPurgedSince(writeRevision)
        }
        let purgedDuringWrite = pathsPurgedSince(writeRevision)
        if !purgedDuringWrite.isEmpty {
            tracks.removeAll { purgedDuringWrite.contains($0.id) }
            failed.subtract(purgedDuringWrite)
            pendingImports.formUnion(purgedDuringWrite)
        }
        failedIDs = failed
        let tombstoneCleared = pruneStaleTombstonesAfterFullScan(
            tracks: tracks,
            previousTracks: previouslyPublished,
            hasPartialFailures: !failed.isEmpty || !result.failedDirectoryPaths.isEmpty
        )
        let tracksChanged = tracks != cachedTracks || tombstoneCleared
        let failedChanged = failed != previousFailed
        let needsReconcile = !hasCompletedDiskRefresh || tracksChanged || failedChanged || !result.failedDirectoryPaths.isEmpty
        if tracksChanged { apply(tracks) }
        if needsReconcile {
            playlistLibrary.reconcileSongs(songForID: localSongLookup(), failedIDs: failed,
                                           failedDirectories: result.failedDirectoryPaths)
            player.reconcileAvailability(songForID: visibleSong(id:))
        }
        var messages = result.issues
        if result.unsupportedCount > 0 { messages.insert("跳过 \(result.unsupportedCount) 个不支持的音频文件。", at: 0) }
        let nextStatus = messages.isEmpty ? cacheWarning : messages.joined(separator: "\n")
        if status != nextStatus { status = nextStatus }
        isInitialLibraryReady = true
        if needsReconcile, cacheWarning == nil, failed.isEmpty, result.failedDirectoryPaths.isEmpty,
           hasRestoredPlaylists, hasRestoredPlayback {
            let live = liveArtworkReferences()
            try await cache.reclaimOrphanedArtwork(at: trackIndexURL, previousTracks: previouslyPublished, retaining: live)
        }
        hasCompletedDiskRefresh = true
    }

    private func liveArtworkReferences() -> [URL] {
        func artworkFile(_ artwork: Artwork) -> URL? {
            if case .file(let url) = artwork { return url }
            return nil
        }
        var urls = playlistLibrary.playlists.compactMap { artworkFile($0.artwork) }
        urls += playlistLibrary.downloadedSnapshotItems.compactMap { artworkFile($0.artwork) }
        urls += playlistLibrary.savedOnlineSongs.values.compactMap(\.artworkURL)
        for preferences in playlistLibrary.preferencesByOwner.values {
            urls += preferences.values.compactMap { $0.retained?.artworkFile }
        }
        func append(from songs: [LibrarySongItem]) {
            for song in songs {
                if let url = artworkFile(song.artwork) { urls.append(url) }
                if let url = song.artworkURL { urls.append(url) }
            }
        }
        append(from: songLibrary.localSongs)
        append(from: songLibrary.onlineSongs)
        append(from: songLibrary.offlineBackedSongs)
        append(from: songLibrary.externalSongs)
        append(from: offlineBacking.activeSongs)
        urls += offlineBacking.scannedAssetsByPath.values.compactMap(\.artworkURL)
        append(from: playlistLibrary.pendingAddition?.songs ?? [])
        append(from: player.queue)
        append(from: player.playbackHistory.map(\.song))
        for songs in playlistLibrary.contents.values { append(from: songs) }
        for songs in playlistLibrary.downloadedContents.values { append(from: songs) }
        return urls
    }

    private func restoreStores() async throws -> Bool {
        guard !hasRestoredPlaylists || !hasRestoredPlayback else { return false }
        let playlistURL = store.appending(path: "playlists.json")
        let queueURL = store.appending(path: "playback.json")
        let needsPlaylists = !hasRestoredPlaylists
        let needsQueue = !hasRestoredPlayback
        async let savedPlaylists: Result<PlaylistLibrary.Snapshot?, Error>? = needsPlaylists
            ? await cache.restore(PlaylistLibrary.Snapshot.self, from: playlistURL) : nil
        async let savedQueue: Result<NowPlayingModel.SavedQueue?, Error>? = needsQueue
            ? await cache.restoreQueue(from: queueURL) : nil
        let (playlists, queue) = await (savedPlaylists, savedQueue)
        try Task.checkCancellation()
        let songForID = localSongLookup()
        if let playlists {
            hasRestoredPlaylists = playlistLibrary.configurePersistence(url: playlistURL, songForID: songForID, restoredState: playlists)
        }
        if let queue {
            configurePlayer()
            let keepsChosenQueue = player.hasCurrent
            if keepsChosenQueue {
                hasRestoredPlayback = true
            } else {
                hasRestoredPlayback = player.restoreQueue(songForID: { songForID($0) }, restoredState: queue)
            }
            if hasRestoredPlayback {
                PerformanceDiagnostics.restoration("queue.ready current=\(player.hasCurrent) count=\(player.occurrences.count) keptChosenQueue=\(keepsChosenQueue)")
            } else if case .failure(let error) = queue {
                AppLogger.failure(AppLogger.library, "queue.read.failed", error: error)
            }
        }
        return (needsPlaylists && hasRestoredPlaylists) || (needsQueue && hasRestoredPlayback)
    }

    private static func trackAlbumIdentity(_ track: LocalTrack) -> String {
        LibraryAlbumIdentity.id(catalogID: nil, directory: track.albumDirectory, artist: track.albumArtist, title: track.album)
    }

    private func pruneTombstones(newlyImported: Set<String>, absentOnDisk: Set<String>, previousTracks: [LocalTrack]) {
        let previousIDs = Set(previousTracks.map(\.id))
        let readdedIDs = newlyImported.subtracting(previousIDs)
        let clearSongIDs = absentOnDisk.union(readdedIDs)
        if !clearSongIDs.isEmpty {
            let storedHidden = Set(defaults.stringArray(forKey: AppDefaultsKey.hiddenSongs) ?? [])
            let updatedHidden = storedHidden.subtracting(clearSongIDs)
            if updatedHidden != storedHidden {
                defaults.set(Array(updatedHidden), forKey: AppDefaultsKey.hiddenSongs)
            }
        }
    }

    private func pruneStaleTombstonesAfterFullScan(
        tracks: [LocalTrack],
        previousTracks: [LocalTrack],
        hasPartialFailures: Bool
    ) -> Bool {
        var changed = false
        let onDiskSongIDs = Set(tracks.map(\.id))
        let previousByID = Dictionary(previousTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let storedHidden = Set(defaults.stringArray(forKey: AppDefaultsKey.hiddenSongs) ?? [])
        if !storedHidden.isEmpty {
            let updatedHidden = storedHidden.filter { id in
                if !onDiskSongIDs.contains(id) {
                    return hasPartialFailures
                }
                if hasCompletedDiskRefresh, previousByID[id] == nil {
                    return false
                }
                return true
            }
            if updatedHidden != storedHidden {
                defaults.set(Array(updatedHidden), forKey: AppDefaultsKey.hiddenSongs)
                changed = true
            }
        }
        if !hasPartialFailures, !deletedAlbums.ids.isEmpty {
            let onDiskLocalAlbums = Set(tracks.map(Self.trackAlbumIdentity))
            let previousLocalAlbums = Set(previousTracks.map(Self.trackAlbumIdentity))
            for albumID in Array(deletedAlbums.ids) where !CatalogRouteIdentity.isCatalogID(albumID) {
                if !onDiskLocalAlbums.contains(albumID) || (hasCompletedDiskRefresh && !previousLocalAlbums.contains(albumID)) {
                    deletedAlbums.remove(albumID)
                    changed = true
                }
            }
        }
        return changed
    }

    func reapplyCachedTracks(notifyPublished: Bool = false) {
        apply(cachedTracks, notifyPublished: notifyPublished)
    }

    func apply(_ tracks: [LocalTrack], notifyPublished: Bool = true) {
        cachedTracks = tracks
        let favorites = Set(defaults.stringArray(forKey: AppDefaultsKey.favoriteSongs) ?? [])
        let pins = Set(defaults.stringArray(forKey: AppDefaultsKey.pinnedSongs) ?? [])
        let hidden = Set(defaults.stringArray(forKey: AppDefaultsKey.hiddenSongs) ?? [])
        var scannedAssets: [String: ScannedBackingAsset] = [:]
        var pureLocalItems: [LibrarySongItem] = []
        pureLocalItems.reserveCapacity(tracks.count)
        for track in tracks {
            let url = track.artworkKey.map { artworkDirectory.appending(path: $0 + ".image") }
            let duration = Int(UInt32(exactly: track.duration.rounded(.towardZero)) ?? 0)
            let isOwnedBacking = offlineBacking.isOwnedBackingPath(track.id, provenance: track.provenance)
                || downloadQueries?.isOwnedBackingPath(track.id, provenance: track.provenance) == true
            if isOwnedBacking {
                scannedAssets[track.id] = ScannedBackingAsset(
                    relativePath: track.id,
                    artworkURL: url,
                    artworkBackdrop: track.artworkBackdrop,
                    duration: duration,
                    year: track.year,
                    provenance: track.provenance
                )
                continue
            }
            guard !hidden.contains(track.id) else { continue }
            let artwork = track.artworkData.flatMap { UIImage(data: $0) }.map { Artwork.image(Image(uiImage: $0)) }
                ?? url.map(Artwork.file) ?? .missing
            let addedOrder = LibraryRecentAdditions.addedOrder(for: track.addedDate)
            let item = LibrarySongItem(id: track.id, title: track.title, artist: track.artist, album: track.album,
                albumArtist: track.albumArtist, trackNumber: track.trackNumber, artwork: artwork,
                albumDirectory: track.albumDirectory, discNumber: track.discNumber ?? 1, artworkData: track.artworkData, artworkURL: url,
                artworkBackdrop: track.artworkBackdrop, duration: duration, isPinned: pins.contains(track.id),
                addedOrder: addedOrder, isFavorite: favorites.contains(track.id), year: track.year)
            pureLocalItems.append(item)
        }
        offlineBacking.updateScannedAssets(scannedAssets)
        songLibrary.replace(pureLocalItems)
        onLocalSongsApplied(localSongs)
        if notifyPublished { notifyLibraryPublished() }
    }
}

actor LocalLibraryTrackCache {
    private var saved: (url: URL, tracks: [LocalTrack])?
    private let backdropPreparer: AlbumArtworkBackdropPreparer
    private let sqliteStore = LocalTrackSQLiteStore()
    private let beforeWrite: (@Sendable () async -> Void)?

    init(backdropPreparer: AlbumArtworkBackdropPreparer = AlbumArtworkBackdropPreparer(),
         beforeWrite: (@Sendable () async -> Void)? = nil) {
        self.backdropPreparer = backdropPreparer
        self.beforeWrite = beforeWrite
    }

    static func artworkDirectory(for trackIndex: URL) -> URL {
        if trackIndex.lastPathComponent == "tracks.sqlite" {
            return trackIndex.deletingLastPathComponent().appending(path: "tracks.json.startup")
        }
        return trackIndex.appendingPathExtension("startup")
    }

    static func legacyJSONURL(for trackIndex: URL) -> URL? {
        guard trackIndex.lastPathComponent == "tracks.sqlite" else { return nil }
        return trackIndex.deletingLastPathComponent().appending(path: "tracks.json")
    }

    func restoreQueue(from url: URL) -> Result<NowPlayingModel.SavedQueue?, Error> {
        Result { try Task.checkCancellation(); return try PlaybackQueuePersistence.load(from: url) }
    }

    func restore<Value: Decodable & Sendable>(_ type: Value.Type, from url: URL) -> Result<Value?, Error> {
        Result { try AtomicJSONStore.read(type, from: url) }
    }

    func prepare(documents: URL, store: URL) throws {
        try Task.checkCancellation()
        _ = try LocalMusicScanner.prepareDirectory(documents: documents)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
    }

    func read(from url: URL) throws -> [LocalTrack]? {
        try Task.checkCancellation()
        saved = nil
        if let tracks = try sqliteStore.readAll(at: url) {
            saved = (url, tracks)
            return tracks
        }
        if let legacyURL = Self.legacyJSONURL(for: url),
           FileManager.default.fileExists(atPath: legacyURL.path) {
            return try AtomicJSONStore.read([LocalTrack].self, from: legacyURL)
        }
        return nil
    }

    func reusableTracks(_ tracks: [LocalTrack], at url: URL) -> [LocalTrack] {
        let directory = Self.artworkDirectory(for: url)
        let existingFiles = Set((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        return tracks.map { track in
            guard let key = track.artworkKey else { return track }
            if existingFiles.contains(key + ".image") { return track }
            var track = track
            track.fingerprint = nil
            return track
        }
    }

    @discardableResult
    func write(_ tracks: [LocalTrack], to url: URL,
               excludingPurgedPaths: (@MainActor @Sendable () -> Set<String>)? = nil) async throws -> [LocalTrack] {
        if let beforeWrite { await beforeWrite() }
        let previous = saved?.url == url ? saved?.tracks : nil
        if let previous, previous == tracks,
           tracks.allSatisfy({ $0.artworkData == nil && ($0.artworkKey == nil || $0.artworkBackdrop != nil) }),
           FileManager.default.fileExists(atPath: url.path),
           await excludingPurgedPaths?().isEmpty != false {
            return tracks
        }
        var normalized = try await externalizeArtwork(tracks, at: url)
        // Artwork preparation may suspend after a scan has already captured deleted tracks.
        if let purged = await excludingPurgedPaths?(), !purged.isEmpty {
            normalized.removeAll { purged.contains($0.id) }
        }
        try Task.checkCancellation()
        _ = try sqliteStore.applyDiff(previous: previous, next: normalized, at: url)
        if let legacyURL = Self.legacyJSONURL(for: url),
           FileManager.default.fileExists(atPath: legacyURL.path) {
            try? FileManager.default.removeItem(at: legacyURL)
        }
        saved = (url, normalized)
        return normalized
    }

    func reclaimOrphanedArtwork(at trackIndex: URL, previousTracks: [LocalTrack] = [], retaining live: [URL] = []) throws {
        try Task.checkCancellation()
        let directory = Self.artworkDirectory(for: trackIndex)
        let properties: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        do {
            let directoryValues = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard directoryValues.isSymbolicLink == false, directoryValues.isDirectory == true else { return }
            let previousKeys = Set(previousTracks.lazy.compactMap(\.artworkKey))
            let candidates = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(properties),
                                                               options: .skipsHiddenFiles).filter { file in
                guard file.pathExtension == "image" else { return false }
                let name = file.deletingPathExtension().lastPathComponent
                return !previousKeys.contains(name) && name.utf8.count == 64
                    && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            guard !candidates.isEmpty else { return }
            let store = trackIndex.deletingLastPathComponent()
            guard let activeKeys = try sqliteStore.distinctArtworkKeys(at: trackIndex) else { return }
            let playlist = try AtomicJSONStore.read(PlaylistLibrary.Snapshot.self, from: store.appending(path: "playlists.json"))
            let queue = try AtomicJSONStore.read(NowPlayingModel.SavedQueue.self, from: store.appending(path: "playback.json"))
            var references = live
            references += previousKeys.union(activeKeys).map { directory.appending(path: $0 + ".image") }
            references += playlist?.onlineSongs?.values.compactMap(\.artworkURL) ?? []
            references += queue?.songs?.compactMap(\.artworkURL) ?? []
            let preferenceFiles = try manager.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("online-playlist-preferences-") && $0.pathExtension == "json" }
            for file in preferenceFiles {
                guard let values = try AtomicJSONStore.read([String: PlaylistLibrary.OnlinePreference].self, from: file) else {
                    return
                }
                references += values.values.compactMap { $0.retained?.artworkFile }
            }
            let uniqueFileURLs = Set(references.lazy.filter(\.isFileURL))
            var retained: Set<String> = Set(minimumCapacity: uniqueFileURLs.count * 2)
            for fileURL in uniqueFileURLs {
                retained.insert(fileURL.standardizedFileURL.path)
                retained.insert(fileURL.resolvingSymlinksInPath().path)
            }
            let unreferenced = try candidates.filter { file in
                guard !retained.contains(file.standardizedFileURL.path),
                      !retained.contains(file.resolvingSymlinksInPath().path) else { return false }
                let values = try file.resourceValues(forKeys: properties)
                return values.isRegularFile == true && values.isSymbolicLink == false
            }
            for file in unreferenced {
                try Task.checkCancellation()
                try manager.removeItem(at: file)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            AppLogger.failure(AppLogger.library, "library.artwork.reclaim", error: error)
        }
    }

    private func externalizeArtwork(_ tracks: [LocalTrack], at url: URL) async throws -> [LocalTrack] {
        try Task.checkCancellation()
        let directory = Self.artworkDirectory(for: url)
        var normalized = tracks
        for index in normalized.indices {
            try Task.checkCancellation()
            guard let data = normalized[index].artworkData else { continue }
            normalized[index].artworkKey = try LocalMusicScanner.storeArtwork(data, in: directory)
            normalized[index].artworkData = nil
        }
        let artworkKeys = Set(normalized.compactMap(\.artworkKey))
        guard !artworkKeys.isEmpty else { return normalized }
        var colors = try await backdropPreparer.cachedColors(for: artworkKeys)
        var batch: [String: Data] = [:]
        var batchSize = 0
        for key in artworkKeys where colors.index(forKey: key) == nil {
            try Task.checkCancellation()
            let file = directory.appending(path: key + ".image")
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { continue }
            batch[key] = data
            batchSize += data.count
            if batch.count >= 16 || batchSize >= 16 * 1_024 * 1_024 {
                let prepared = try await backdropPreparer.prepareAdditionalContent(batch, flushWhenReady: false)
                colors.merge(prepared.mapValues(\.color)) { _, latest in latest }
                batch.removeAll(keepingCapacity: true)
                batchSize = 0
            }
        }
        if !batch.isEmpty {
            let prepared = try await backdropPreparer.prepareAdditionalContent(batch, flushWhenReady: false)
            colors.merge(prepared.mapValues(\.color)) { _, latest in latest }
        }
        await backdropPreparer.flush()
        for index in normalized.indices {
            try Task.checkCancellation()
            guard let key = normalized[index].artworkKey, let color = colors[key] else { continue }
            normalized[index].artworkBackdrop = color
        }
        return normalized
    }
}
