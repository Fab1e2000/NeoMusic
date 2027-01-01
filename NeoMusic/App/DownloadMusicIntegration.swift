import SwiftUI
import Observation

@MainActor
protocol DownloadLoginPresenting: AnyObject {
    func requestLoginForDownloadAction()
}

@MainActor
private struct DownloadManagedQueryService: ManagedDownloadQuerying {
    weak var integration: DownloadMusicIntegration?

    func offlineBacking(for songID: String) -> OfflineBacking? {
        integration?.offlineBacking(for: songID)
    }

    func hasOfflineBacking(for songID: String) -> Bool {
        integration?.offlineBacking(for: songID) != nil
    }

    func isOwnedBackingPath(_ relativePath: String, provenance: LocalTrackProvenance?) -> Bool {
        integration?.isOwnedBackingPath(relativePath, provenance: provenance) ?? false
    }

    func offlineSong(for songID: String) -> LibrarySongItem? {
        integration?.resolveOfflineSong(for: songID)
    }
}

@MainActor
private struct DownloadCollectionCoordinator: CollectionDownloadCoordinating {
    weak var integration: DownloadMusicIntegration?

    func downloadCollection(_ route: LibraryRoute) -> Bool {
        integration?.downloadCollection(route) ?? false
    }

    func removeDownloadedCollection(_ route: LibraryRoute) -> Bool {
        integration?.removeDownloadedCollection(route) ?? false
    }

    func downloadedState(for route: LibraryRoute) -> Bool? {
        integration?.downloadedState(for: route)
    }

    func canDownloadCollection(_ route: LibraryRoute) -> Bool {
        integration?.canDownloadCollection(route) ?? false
    }

    func canRemoveDownloadedCollection(_ route: LibraryRoute) -> Bool {
        integration?.canRemoveDownloadedCollection(route) ?? false
    }

    func stopDownloadingCollection(_ route: LibraryRoute) {
        integration?.stopDownloadingCollection(route)
    }
}

@MainActor
private struct DownloadPlaylistHandler: PlaylistDownloadHandling {
    weak var integration: DownloadMusicIntegration?

    var canRemoveDownloadedPlaylist: Bool {
        integration?.account.downloads != nil
    }

    func offlineSong(for songID: String) -> LibrarySongItem? {
        integration?.resolveOfflineSong(for: songID)
    }

    func isPendingOrOwnedDownloadPath(_ songID: String) -> Bool {
        integration?.isOwnedBackingPath(songID, provenance: nil) ?? false
    }

    func localTracksRemoved(from playlistID: String, songIDs: Set<String>) {
        integration?.handleLocalTracksRemoved(from: playlistID, removed: songIDs)
    }

    func removeDownloadedPlaylist(id: Int64) {
        integration?.removeDownloadedPlaylist(id: id)
    }
}

@MainActor
private struct DownloadCommandHandler: LibraryDownloadCommandHandling {
    weak var integration: DownloadMusicIntegration?

    func canDownload(_ song: LibrarySongItem) -> Bool {
        integration?.canDownloadSong(song) ?? false
    }

    func canRemove(_ song: LibrarySongItem) -> Bool {
        integration?.canRemoveDownloadedSong(song) ?? false
    }

    func download(_ songs: [LibrarySongItem]) {
        integration?.downloadSongs(songs)
    }

    func stop(_ songs: [LibrarySongItem]) {
        integration?.stopDownloadingSongs(songs)
    }

    func remove(_ songs: [LibrarySongItem]) {
        integration?.removeDownloadedSongs(songs)
    }

    func retryStorageRestore() async {
        await integration?.retryStorageRestore()
    }
}

@MainActor
final class DownloadMusicIntegration: LocalLibraryRuntimeObserving {
    let account: NeteaseAccount
    private let container: AppContainer
    private let runtimeOverride: LocalLibraryRuntime?
    private var runtime: LocalLibraryRuntime { runtimeOverride ?? container.runtime }
    private var offlineBackingRegistry: OfflineBackingRegistry { runtime.offlineBacking }
    private struct Preparation {
        let id: UUID
        let songIDs: [Int64]?
        let task: Task<Void, Never>
    }
    private var resolving: [LibraryRoute: Preparation] = [:]
    private var publishing = false
    private var metadataTask: Task<Void, Never>?
    private var metadataGeneration = 0
    private var metadataInputRevision: UInt64 = 0
    private var metadataPlan: MetadataPlan?
    private var needsAvailabilityRefresh = true
    private var removesMissingFiles = false
    private var pendingMetadataPass = false
    private var importingPaths: Set<String> = []
    private var progressIndex = ProgressIndex()
    private var pendingRemovedPaths: Set<String> = []
    private weak var loginPresenter: (any DownloadLoginPresenting)?

    func setLoginPresenter(_ presenter: (any DownloadLoginPresenting)?) {
        loginPresenter = presenter
    }

    convenience init(account: NeteaseAccount) {
        self.init(account: account, container: .shared)
    }

    init(account: NeteaseAccount, container: AppContainer, runtime: LocalLibraryRuntime? = nil) {
        self.account = account
        self.container = container
        runtimeOverride = runtime
        account.downloads?.resumeBackgroundSession = { [weak account] in
            await account?.restoreCachedContent()
            await account?.resumeRestoredDownloads()
        }
    }

    func localLibraryDidPublishLocalSongs() {
        scheduleMetadataPublication(removeMissingFiles: true)
    }

    func makeManagedDownloadQuery() -> any ManagedDownloadQuerying {
        DownloadManagedQueryService(integration: self)
    }

    func makeCollectionDownloadCoordinator() -> any CollectionDownloadCoordinating {
        DownloadCollectionCoordinator(integration: self)
    }

    func makePlaylistDownloadHandler() -> any PlaylistDownloadHandling {
        DownloadPlaylistHandler(integration: self)
    }

    func makeDownloadCommandHandler() -> any LibraryDownloadCommandHandling {
        DownloadCommandHandler(integration: self)
    }

    /// Connects NeteaseDownloadStore callbacks and local-library observation without mutating
    /// shared `AppContainer` service slots (installed atomically by `AppRuntime`).
    func connectStore() {
        guard let store = account.downloads else { return }
        let runtime = runtime
        observePlaylists()
        account.music?.onPlaylistTracksRemoved = { [weak store] owner, playlist, ids in
            guard let store, store.userID == owner else { return }
            store.playlistTracksRemoved(key: "playlist:\(playlist)", songIDs: ids)
        }
        store.onProgressChanged = { [weak self] in self?.publishProgress($0) }
        store.onFileCommitted = { [weak self] path, artwork in
            guard let self else { return }
            self.importingPaths.insert(path)
            runtime.enqueueImport(path, fallbackArtwork: artwork) { [weak self] in
                guard let self else { return }
                self.importingPaths.remove(path)
                self.scheduleMetadataPublication(revalidateFiles: true)
            }
        }
        store.onChange = { [weak self, weak store] in
            guard let self, let store else { return }
            let downloads = self.container.downloads
            if downloads.storageRestoreError != store.storageRestoreError {
                downloads.storageRestoreError = store.storageRestoreError
            }
            self.publishStates()
        }
        container.downloads.storageRestoreError = store.storageRestoreError
        store.onRecordsRemoved = { [weak self] removed in
            guard let self else { return }
            self.metadataInputRevision &+= 1
            let paths = Set(removed.map(\.relativePath))
            let logicalIDs = Set(removed.compactMap { record -> String? in
                guard let owner = record.ownerID else { return nil }
                return OnlineSongIdentity.format(owner: owner, song: record.songID)
            })
            self.pendingRemovedPaths.formUnion(paths)
            self.offlineBackingRegistry.removeBackings(logicalIDs: logicalIDs, removedPaths: paths)
            self.container.songLibrary.replaceOfflineBacked(self.offlineBackingRegistry.activeSongs)
            self.runtime.purgeRemovedFiles(paths)
            self.publishStates()
            self.container.playlistLibrary.reconcileOfflineAvailability()
            self.container.player.reconcileOfflineAvailability()
        }
        store.onRecordsChanged = { [weak self] in
            guard let self else { return }
            self.metadataInputRevision &+= 1
            self.scheduleMetadataPublication(removeMissingFiles: true)
        }
        runtime.addObserver(self)
    }

    /// Standalone connection helper (primarily for isolated tests without `AppRuntime`).
    func connect() {
        connectStore()
        guard account.downloads != nil else { return }
        let assembly = OnlineServiceAssembly.make(
            container: container,
            downloads: self,
            onlineLibrary: nil,
            home: nil
        )
        container.installOnlineServices(assembly, runtimeOverride: runtimeOverride)
    }

    func resolveOfflinePlaybackResource(for id: String) -> PlaybackResource? {
        guard let store = account.downloads,
              let owner = store.userID,
              let parsed = OnlineSongIdentity.parse(id),
              parsed.owner == owner,
              let url = store.resource(songID: parsed.song) else { return nil }
        return PlaybackResource(url: url, quality: store.records[parsed.song]?.quality.rawValue, isDownloaded: true)
    }

    func offlineBacking(for id: String) -> OfflineBacking? {
        offlineBackingRegistry.backing(for: id)
    }

    func isOwnedBackingPath(_ relativePath: String, provenance: LocalTrackProvenance?) -> Bool {
        if offlineBackingRegistry.isOwnedBackingPath(relativePath, provenance: provenance) {
            return true
        }
        if let store = account.downloads {
            if let record = store.record(at: relativePath), record.ownerID != nil {
                return true
            }
            if !store.isRestored && relativePath.hasPrefix(NeteaseDownloadStore.downloadPathPrefix) {
                return true
            }
        }
        return false
    }

    func resolveOfflineSong(for id: String) -> LibrarySongItem? {
        if let backed = offlineBackingRegistry.song(for: id) {
            return backed
        }
        guard let store = account.downloads,
              let activeOwner = store.userID,
              let parsed = OnlineSongIdentity.parse(id),
              parsed.owner == activeOwner,
              let record = store.records[parsed.song],
              store.availableFileIDs.contains(parsed.song) else { return nil }
        return song(record, id: id, isAvailable: true)
    }

    func handleLocalTracksRemoved(from playlist: String, removed: Set<String>) {
        guard let store = account.downloads else { return }
        let remaining = Set(localPlaylistIDs(.playlist(playlist)) ?? [])
        let ids = Set(removed.compactMap { activeOwnerSongID($0) }).subtracting(remaining)
        store.playlistTracksRemoved(key: "local:\(playlist)", songIDs: ids)
    }

    func removeDownloadedPlaylist(id: Int64) {
        guard let store = account.downloads else { return }
        let toasts = container.toasts
        Task {
            do { try await store.removeCollection(key: "playlist:\(id)") }
            catch { toasts.show(.error(error.localizedDescription)) }
        }
    }

    func downloadCollection(_ route: LibraryRoute) -> Bool {
        download(route)
    }

    func removeDownloadedCollection(_ route: LibraryRoute) -> Bool {
        guard let store = account.downloads, let owner = store.userID, let ids = removalIDs(route) else { return false }
        let songs = ids.compactMap { songID -> LibrarySongItem? in
            guard let record = store.records[songID] else { return nil }
            let logicalID = OnlineSongIdentity.format(owner: owner, song: songID)
            return offlineBackingRegistry.song(for: logicalID) ?? song(record, id: logicalID, isAvailable: true)
        }
        container.downloads.requestRemoval(songs)
        return true
    }

    func downloadedState(for route: LibraryRoute) -> Bool? {
        guard let store = account.downloads, let owner = store.userID else {
            if case .album(let id) = route, !CatalogRouteIdentity.isCatalogID(id) { return nil }
            return collectionKey(route) == nil ? nil : false
        }
        guard let ids = downloadedStateIDs(route), !ids.isEmpty else {
            if case .album(let id) = route, !CatalogRouteIdentity.isCatalogID(id) { return nil }
            return collectionKey(route) == nil ? nil : false
        }
        return ids.allSatisfy { offlineBackingRegistry.hasBacking(for: OnlineSongIdentity.format(owner: owner, song: $0)) }
    }

    func canDownloadCollection(_ route: LibraryRoute) -> Bool {
        collectionKey(route) != nil || localPlaylistIDs(route)?.isEmpty == false
    }

    func canRemoveDownloadedCollection(_ route: LibraryRoute) -> Bool {
        guard let store = account.downloads, let owner = store.userID, let ids = removalIDs(route) else { return false }
        return ids.contains { offlineBackingRegistry.hasBacking(for: OnlineSongIdentity.format(owner: owner, song: $0)) }
    }

    func stopDownloadingCollection(_ route: LibraryRoute) {
        guard let store = account.downloads else { return }
        LibraryHaptics.impact()
        let preparation = resolving[route]
        if let preparation {
            resolving.removeValue(forKey: route)
            preparation.task.cancel()
            publishStates()
        }
        if let key = collectionKey(route) { Task { await store.stopCollection(key: key) } }
        else if case .playlist(let playlist) = route {
            let ids = preparation?.songIDs ?? localPlaylistIDs(route) ?? []
            Task { await store.stopSongSelection(songIDs: ids, localPlaylistID: playlist) }
        }
    }

    func canDownloadSong(_ song: LibrarySongItem) -> Bool {
        activeOrGuestSongID(song.id) != nil
    }

    func canRemoveDownloadedSong(_ song: LibrarySongItem) -> Bool {
        offlineBackingRegistry.hasBacking(for: song.id)
    }

    func downloadSongs(_ songs: [LibrarySongItem]) {
        guard let store = account.downloads else { return }
        enqueue { try await store.enqueue(songIDs: songs.compactMap { self.activeOrGuestSongID($0.id) }) }
    }

    func stopDownloadingSongs(_ songs: [LibrarySongItem]) {
        guard let store = account.downloads else { return }
        Task { await store.stopSongSelection(songIDs: songs.compactMap { self.activeOwnerSongID($0.id) }) }
    }

    func removeDownloadedSongs(_ songs: [LibrarySongItem]) {
        guard let store = account.downloads else { return }
        let toasts = container.toasts
        Task {
            let ids = songs.compactMap { self.activeOwnerSongID($0.id) }
            do { try await store.remove(songIDs: ids) }
            catch { toasts.show(.error(error.localizedDescription)) }
        }
    }

    struct MetadataPlan: Sendable {
        let activeOwnerID: Int64?
        let availableSongIDs: Set<Int64>
        let missingPaths: [String]
        let albumGroups: [(albumID: Int64, firstRecord: NeteaseDownloadRecord)]
        let collectionPlaylists: [(id: String, collection: NeteaseDownloadCollection)]
    }

    /// Idempotently normalizes legacy `"网易云/..."` song IDs across UserDefaults, PlaylistLibrary,
    /// and NowPlayingModel using authoritative download records and scanned audio provenance tags.
    @discardableResult
    func normalizeLegacyPersistence() -> Bool {
        guard let store = account.downloads, store.isRestored else { return false }
        if case .signedIn(let owner) = account.restoredPlaybackIdentity {
            container.playlistLibrary.restoreOnlineIdentity(ownerID: owner)
        }
        let ownedMap = store.allOwnedPathToLogicalID
        offlineBackingRegistry.update(
            activeOwnerID: store.userID.map(String.init),
            activeBackings: offlineBackingRegistry.activeBackingsByID,
            allOwnedPathToLogicalID: ownedMap
        )
        runtime.reapplyCachedTracks(notifyPublished: false)
        let fullLegacyMap = offlineBackingRegistry.legacyPathToLogicalID
        guard !fullLegacyMap.isEmpty else { return false }
        let changed = LegacySongIDNormalizer.normalizeAll(
            map: fullLegacyMap,
            defaults: runtime.defaults,
            playlistLibrary: container.playlistLibrary,
            player: container.player,
            resolveSong: { [weak self] id in
                guard let self else { return nil }
                if let song = self.container.songLibrary.song(id: id) ?? self.offlineBackingRegistry.song(for: id) {
                    return song
                }
                guard let store = self.account.downloads,
                      let activeOwner = store.userID,
                      let parsed = OnlineSongIdentity.parse(id),
                      parsed.owner == activeOwner,
                      let record = store.records[parsed.song] else { return nil }
                return self.song(record, id: id)
            }
        )
        return changed
    }

    func restore() async {
        await account.downloads?.restore()
        guard !Task.isCancelled else { return }
        runtime.reapplyCachedTracks(notifyPublished: false)
        await publishMetadataAsync()
        guard !Task.isCancelled else { return }
        if runtime.isInitialLibraryReady, normalizeLegacyPersistence() {
            await publishMetadataAsync()
        }
    }

    func retryStorageRestore() async {
        await account.downloads?.restore()
        guard !Task.isCancelled, account.downloads?.isRestored == true else { return }
        await account.resumeRestoredDownloads()
        guard !Task.isCancelled else { return }
        runtime.reapplyCachedTracks(notifyPublished: false)
        await publishMetadataAsync()
        guard !Task.isCancelled else { return }
        if normalizeLegacyPersistence() {
            await publishMetadataAsync()
            container.playlistLibrary.reconcileOfflineAvailability()
            container.player.reconcileAvailability(songForID: container.runtime.visibleSong(id:))
        }
    }

    func scheduleMetadataPublication(revalidateFiles: Bool = false, removeMissingFiles: Bool = false) {
        if revalidateFiles || removeMissingFiles {
            needsAvailabilityRefresh = true
            removesMissingFiles = removeMissingFiles || removesMissingFiles
        }
        pendingMetadataPass = true
        guard metadataTask == nil else { return }
        metadataGeneration &+= 1
        let generation = metadataGeneration
        metadataTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.metadataGeneration == generation else { return }
            await self.runOffMainMetadataPublicationLoop(generation: generation)
            if self.metadataGeneration == generation { self.metadataTask = nil }
        }
    }

    func publishMetadataAsync() async {
        scheduleMetadataPublication()
        await finishPendingMetadataPublication()
    }

    func finishPendingMetadataPublication() async {
        while let task = metadataTask, !Task.isCancelled {
            await task.value
        }
    }

    private func runOffMainMetadataPublicationLoop(generation: Int) async {
        while !Task.isCancelled, metadataGeneration == generation,
              (pendingMetadataPass || needsAvailabilityRefresh || removesMissingFiles || !pendingRemovedPaths.isEmpty || metadataPlan == nil) {
            pendingMetadataPass = false
            guard let store = account.downloads else { return }
            if needsAvailabilityRefresh || metadataPlan == nil || metadataPlan?.activeOwnerID != store.userID {
                needsAvailabilityRefresh = false
                let snapshotOwnerID = store.userID
                let snapshotRecords = store.records
                let snapshotAllRecords = store.allRecords
                let snapshotCollections = store.collections
                let planRevision = metadataInputRevision
                let plan = await Self.prepareMetadataPlanInBackground(
                    activeOwnerID: snapshotOwnerID,
                    records: snapshotRecords,
                    allRecords: snapshotAllRecords,
                    collections: snapshotCollections,
                    musicDirectory: store.musicDirectory
                )
                guard !Task.isCancelled, metadataGeneration == generation else { return }
                guard planRevision == metadataInputRevision,
                      store.userID == snapshotOwnerID,
                      store.records == snapshotRecords,
                      store.allRecords == snapshotAllRecords,
                      store.collections == snapshotCollections else {
                    needsAvailabilityRefresh = true
                    pendingMetadataPass = true
                    continue
                }
                metadataPlan = plan
                store.reconcileFileAvailability(readyAvailableSongIDs(in: plan, store: store))
            }
            guard let plan = metadataPlan else { return }
            store.reconcileFileAvailability(readyAvailableSongIDs(in: plan, store: store))
            let shouldRemoveMissingFiles = removesMissingFiles
            removesMissingFiles = false
            var pathsToRemove = shouldRemoveMissingFiles ? plan.missingPaths : []
            if !pendingRemovedPaths.isEmpty {
                pathsToRemove.append(contentsOf: pendingRemovedPaths)
                pendingRemovedPaths.removeAll()
            }
            let uniquePathsToRemove = Array(Set(pathsToRemove)).sorted()
            applyMetadataPlan(plan, store: store, purgingLocalPaths: Set(uniquePathsToRemove))
            if !uniquePathsToRemove.isEmpty {
                let runtime = runtime, paths = uniquePathsToRemove
                let removal = Task { await runtime.removeMissingFiles(paths) }
                await removal.value
            }
        }
    }

    @concurrent private static func prepareMetadataPlanInBackground(
        activeOwnerID: Int64?,
        records: [Int64: NeteaseDownloadRecord],
        allRecords: [NeteaseDownloadKey: NeteaseDownloadRecord],
        collections: [String: NeteaseDownloadCollection],
        musicDirectory: URL
    ) async -> MetadataPlan {
        prepareMetadataPlan(
            activeOwnerID: activeOwnerID,
            records: records,
            allRecords: allRecords,
            collections: collections,
            musicDirectory: musicDirectory
        )
    }

    nonisolated static func prepareMetadataPlan(
        activeOwnerID: Int64? = nil,
        records: [Int64: NeteaseDownloadRecord],
        allRecords: [NeteaseDownloadKey: NeteaseDownloadRecord]? = nil,
        collections: [String: NeteaseDownloadCollection],
        musicDirectory: URL
    ) -> MetadataPlan {
        let root = musicDirectory.standardizedFileURL
        var availableSongIDs = Set<Int64>()
        availableSongIDs.reserveCapacity(records.count)
        var missingPathsSet: Set<String> = []
        var availableRecords: [NeteaseDownloadRecord] = []
        availableRecords.reserveCapacity(records.count)

        for record in records.values {
            if Task.isCancelled { break }
            let path = record.relativePath
            guard let url = try? NeteaseDownloadStore.ownedFile(path, root: root) else { continue }
            if NeteaseDownloadStore.isRegularFile(url) {
                availableSongIDs.insert(record.songID)
                availableRecords.append(record)
            } else if !FileManager.default.fileExists(atPath: url.path) {
                missingPathsSet.insert(path)
            }
        }
        if let allRecords {
            for record in allRecords.values {
                if Task.isCancelled { break }
                let path = record.relativePath
                guard let url = try? NeteaseDownloadStore.ownedFile(path, root: root) else { continue }
                if !NeteaseDownloadStore.isRegularFile(url), !FileManager.default.fileExists(atPath: url.path) {
                    missingPathsSet.insert(path)
                }
            }
        }
        let albumGroups = Self.makeAlbumGroups(from: availableRecords)
        let collectionPlaylists = collections.values
            .filter { $0.kind == .playlist }
            .sorted { $0.key < $1.key }
            .map { (id: PlaylistRouteIdentity.downloadedID($0.id), collection: $0) }

        return MetadataPlan(
            activeOwnerID: activeOwnerID,
            availableSongIDs: availableSongIDs,
            missingPaths: missingPathsSet.sorted(),
            albumGroups: albumGroups,
            collectionPlaylists: collectionPlaylists
        )
    }

    nonisolated private static func makeAlbumGroups(from records: some Sequence<NeteaseDownloadRecord>) -> [(albumID: Int64, firstRecord: NeteaseDownloadRecord)] {
        var albumsByID: [Int64: NeteaseDownloadRecord] = [:]
        for record in records {
            guard let albumID = record.song.albumID, albumID > 0 else { continue }
            let previous = albumsByID[albumID]
            if previous == nil || previous.map({ (record.downloadedAt, record.songID) < ($0.downloadedAt, $0.songID) }) == true {
                albumsByID[albumID] = record
            }
        }
        return albumsByID.keys.sorted().compactMap { id in
            albumsByID[id].map { (albumID: id, firstRecord: $0) }
        }
    }

    private func readyAvailableSongIDs(in plan: MetadataPlan, store: NeteaseDownloadStore) -> Set<Int64> {
        guard !importingPaths.isEmpty else { return plan.availableSongIDs }
        return plan.availableSongIDs.filter { id in
            guard let path = store.records[id]?.relativePath, importingPaths.contains(path) else { return true }
            return offlineBackingRegistry.scannedAsset(at: path) != nil
        }
    }

    private func applyMetadataPlan(_ plan: MetadataPlan, store: NeteaseDownloadStore, purgingLocalPaths: Set<String> = []) {
        guard !publishing else { return }
        publishing = true
        defer { publishing = false }
        let readySongIDs = readyAvailableSongIDs(in: plan, store: store)
        if !purgingLocalPaths.isEmpty {
            runtime.purgeRemovedFiles(purgingLocalPaths)
        }
        let allOwnedPaths = store.allOwnedPathToLogicalID
        let hadPathMismatch = offlineBackingRegistry.ownedBackingPaths != Set(allOwnedPaths.keys)
            || container.songLibrary.songs.contains { allOwnedPaths[$0.id] != nil }
        if hadPathMismatch {
            offlineBackingRegistry.update(
                activeOwnerID: store.userID.map(String.init),
                activeBackings: offlineBackingRegistry.activeBackingsByID,
                allOwnedPathToLogicalID: allOwnedPaths
            )
            runtime.reapplyCachedTracks(notifyPublished: false)
        }

        let previousBackings = offlineBackingRegistry.activeBackingsByID
        var activeBackings: [String: OfflineBacking] = [:]
        if let owner = store.userID {
            activeBackings.reserveCapacity(readySongIDs.count)
            for songID in readySongIDs {
                guard let record = store.records[songID], record.ownerID == owner else { continue }
                let logicalID = OnlineSongIdentity.format(owner: owner, song: songID)
                let asset = offlineBackingRegistry.scannedAsset(at: record.relativePath)
                let projected = song(record, id: logicalID, isAvailable: true, scannedAsset: asset)
                activeBackings[logicalID] = OfflineBacking(
                    logicalID: logicalID,
                    ownerID: String(owner),
                    remoteSongID: songID,
                    relativePath: record.relativePath,
                    lyricsRelativePath: NeteaseDownloadStore.indexedLyricsPath(record),
                    qualityRawValue: record.quality.rawValue,
                    downloadedAt: record.downloadedAt,
                    song: projected
                )
            }
        }
        offlineBackingRegistry.update(
            activeOwnerID: store.userID.map(String.init),
            activeBackings: activeBackings,
            allOwnedPathToLogicalID: allOwnedPaths
        )

        let indexedBackings = activeBackings.values.filter {
            offlineBackingRegistry.scannedAsset(at: $0.relativePath) != nil
        }
        let readyAlbumGroups = indexedBackings.count == plan.availableSongIDs.count
            ? plan.albumGroups
            : Self.makeAlbumGroups(from: indexedBackings.compactMap { store.records[$0.remoteSongID] })
        let unmatchedCloudSongs = indexedBackings.map(\.song).filter { $0.artistReferences.isEmpty }
        if !unmatchedCloudSongs.isEmpty {
            container.artistPreferences.registerLocalCredits(in: unmatchedCloudSongs)
        }
        let updatedAlbums = makeDownloadedAlbums(albumGroups: readyAlbumGroups, backings: activeBackings)
        if container.catalog.downloadedAlbums != updatedAlbums {
            container.catalog.downloadedAlbums = updatedAlbums
        }

        let previousCatalogRevision = container.songLibrary.catalogRevision
        container.songLibrary.applyBatch(
            offlineBackedSongs: offlineBackingRegistry.activeSongs,
            forceCatalogRefresh: previousBackings != activeBackings
        )

        var items: [LibraryPlaylistItem] = []
        var contents: [String: [LibrarySongItem]] = [:]
        var aliases: [String: String] = [:]
        items.reserveCapacity(plan.collectionPlaylists.count)
        contents.reserveCapacity(plan.collectionPlaylists.count)
        for entry in plan.collectionPlaylists {
            let collection = entry.collection
            guard collection.ownerID == store.userID else { continue }
            let id = entry.id
            let songs = collection.orderedSongIDs.map { value -> LibrarySongItem in
                let identity = OnlineSongIdentity.format(owner: collection.ownerID, song: value)
                if let backed = activeBackings[identity]?.song { return backed }
                guard let record = store.records[value] else { return .unavailable(identity) }
                return song(record, id: identity, isAvailable: readySongIDs.contains(value))
            }
            let category = account.home?.officialPlaylistCategory(id: collection.id)
            let title = NeteasePlaylistTitle.display(collection.title, creator: collection.artist, category: category)
            let cover = RadarPlaylistTheme.match(title: collection.title, creator: collection.artist, category: category)
                .map(RadarPlaylistArtworkStore.cardArtwork(for:))
                ?? songs.first?.artwork ?? .playlist
            var item = LibraryPlaylistItem(id: id, title: title, artwork: cover, subtitle: NeteaseBrandText.display(collection.artist))
            item.isDownloadedSnapshot = true
            items.append(container.playlistLibrary.applyingDownloadedPreference(to: item))
            contents[id] = songs
            if let owner = account.music?.userID, owner == collection.ownerID {
                if account.music?.playlists.first(where: \.isFavorites)?.id == collection.id {
                    aliases[id] = "favorites"
                } else {
                    aliases[id] = "netease-playlist:\(owner):\(collection.id)"
                }
            }
        }
        container.playlistLibrary.replaceDownloadedPlaylists(items: items, songs: contents, onlineAliases: aliases)
        publishStates()
        container.playlistLibrary.reconcileOfflineAvailability()
        if container.songLibrary.catalogRevision != previousCatalogRevision {
            container.player.reconcileAvailability(songForID: container.runtime.visibleSong(id:))
        } else {
            container.player.reconcileOfflineAvailability()
        }
    }

    private func song(_ record: NeteaseDownloadRecord, id: String, isAvailable: Bool? = nil,
                      scannedAsset: ScannedBackingAsset? = nil) -> LibrarySongItem {
        let asset = scannedAsset ?? offlineBackingRegistry.scannedAsset(at: record.relativePath)
        let value = record.song
        let hasFile = isAvailable ?? (account.downloads?.availableFileIDs.contains(value.id) == true)
        let owner = OnlineSongIdentity.parseOwnerAndSong(id).flatMap { Int64($0.ownerID) } ?? record.ownerID ?? account.profile?.userID
        let artwork: Artwork
        let artworkURL: URL?
        if let localCoverURL = asset?.artworkURL, FileManager.default.fileExists(atPath: localCoverURL.path) {
            artwork = .file(localCoverURL)
            artworkURL = localCoverURL
        } else {
            let fallback = fallbackOnlineArtwork(for: value.artworkURL, owner: owner)
            artwork = fallback.artwork
            artworkURL = fallback.url
        }
        return OnlineSongProjector.makeSong(
            value,
            id: id,
            artwork: artwork,
            artworkURL: artworkURL,
            favorite: account.songFavorite(value.id, owner: owner) ?? .unliked,
            downloaded: .init(
                record: record,
                scannedAsset: asset,
                unavailabilityReason: !hasFile && account.music?.userID == nil ? "请登录网易云账号后重试" : nil
            )
        )
    }

    private func fallbackOnlineArtwork(for remote: URL?, owner: Int64?) -> (artwork: Artwork, url: URL?) {
        guard let remote else { return (.missing, nil) }
        if let music = account.music, let musicOwner = music.userID, owner == nil || musicOwner == owner {
            if let file = music.cachedArtworkURL(remote) { return (.file(file), file) }
            return (.deferred(id: DeferredArtworkKey(domain: .music, session: music.sessionRevision, url: remote).rawValue, placeholder: .missing), nil)
        }
        if let home = account.home, let homeOwner = home.userID, owner == nil || homeOwner == owner {
            if let file = home.cachedArtworkURL(remote: remote) { return (.file(file), file) }
            return (.deferred(id: DeferredArtworkKey(domain: .home, session: home.sessionRevision, url: remote).rawValue, placeholder: .missing), nil)
        }
        return (.missing, nil)
    }

    private func makeDownloadedAlbums(
        albumGroups: [(albumID: Int64, firstRecord: NeteaseDownloadRecord)],
        backings: [String: OfflineBacking]
    ) -> [LibraryShelfItem] {
        return albumGroups.map { albumID, first in
            let routeID = "catalog:album:\(albumID)"
            let logicalID = first.canonicalLogicalID
            let song = backings[logicalID]?.song
            let asset = offlineBackingRegistry.scannedAsset(at: first.relativePath)
            let subtitle = first.metadata.albumArtist.isEmpty ? first.song.artist : first.metadata.albumArtist
            return LibraryShelfItem(
                id: routeID,
                title: first.song.album,
                subtitle: subtitle,
                artwork: song?.artwork ?? asset?.artworkURL.map(Artwork.file) ?? .missing,
                route: .album(routeID),
                isInLibrary: false,
                addedOrder: LibraryRecentAdditions.addedOrder(for: first.downloadedAt),
                year: first.metadata.year ?? asset?.year,
                albumBackdrop: song?.artworkBackdrop ?? asset?.artworkBackdrop
            )
        }
    }

    static func guestDownloadSongID(_ id: String) -> Int64? {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0] == "catalog-guest" || parts[0] == "home-guest" || parts[0] == "search-guest",
              let songID = Int64(parts[1]), songID > 0 else { return nil }
        return songID
    }

    private func activeOwnerSongID(_ id: String) -> Int64? {
        guard let parsed = OnlineSongIdentity.parse(id) else { return nil }
        guard let activeOwner = account.downloads?.userID else { return nil }
        return parsed.owner == activeOwner ? parsed.song : nil
    }

    private func activeOrGuestSongID(_ id: String) -> Int64? {
        if let parsed = OnlineSongIdentity.parseOwnerAndSong(id) {
            if let activeOwner = account.downloads?.userID {
                return Int64(parsed.ownerID) == activeOwner ? parsed.songID : nil
            }
            return parsed.songID
        }
        return Self.guestDownloadSongID(id)
    }

    private static func albumID(_ id: String) -> Int64? {
        CatalogRouteIdentity.parseAlbumID(id)
    }

    private func collectionKey(_ route: LibraryRoute) -> String? {
        switch route {
        case .album(let id):
            if let value = Self.albumID(id) { return "album:\(value)" }
        case .playlist(let id):
            let identity = PlaylistRouteIdentity(id)
            if identity == .favorites, let value = account.music?.playlists.first(where: \.isFavorites)?.id { return "playlist:\(value)" }
            if let value = identity.onlinePlaylistNumber { return "playlist:\(value)" }
        default: break
        }
        return nil
    }

    private func sourceKey(for route: LibraryRoute) -> String {
        if let key = collectionKey(route) { return key }
        switch route {
        case .playlist(let id):
            let identity = PlaylistRouteIdentity(id)
            if identity == .favorites { return "favorites" }
            if case .downloaded(let number) = identity { return "playlist:\(number)" }
            if let number = identity.onlinePlaylistNumber { return "playlist:\(number)" }
            return "local:\(id)"
        case .downloadedPlaylist(let id):
            if id == "favorites", let favID = account.music?.playlists.first(where: \.isFavorites)?.id {
                return "playlist:\(favID)"
            }
            if let number = PlaylistRouteIdentity(id).onlinePlaylistNumber {
                return "playlist:\(number)"
            }
            return "downloaded:\(id)"
        case .album(let id), .downloadedAlbum(let id):
            if let albumID = Self.albumID(id) { return "album:\(albumID)" }
            return "album:\(id)"
        default:
            return String(describing: route)
        }
    }

    private func collectionIDs(_ route: LibraryRoute) -> [Int64]? {
        guard let key = collectionKey(route), let store = account.downloads else { return nil }
        if let collection = store.collections[key] { return collection.orderedSongIDs }
        return nil
    }

    private func localPlaylistIDs(_ route: LibraryRoute) -> [Int64]? {
        guard case .playlist(let id) = route, let playlist = container.playlistLibrary.playlist(id),
              !playlist.isReadOnly else { return nil }
        return container.playlistLibrary.songs(in: id).compactMap { activeOwnerSongID($0.id) }
    }

    private func currentPlaylistSongIDs(_ route: LibraryRoute) -> [Int64]? {
        guard case .playlist(let id) = route else { return nil }
        let identity = PlaylistRouteIdentity(id)
        if identity == .favorites {
            let visibleIDs = container.favorites.compactMap { activeOwnerSongID($0.id) }
            let likedIDs = account.music?.likedIDs.sorted() ?? []
            let merged = Self.mergedUniqueSongIDs(visibleIDs, likedIDs)
            return merged.isEmpty ? nil : merged
        }
        let visibleIDs = container.playlistLibrary.songs(in: id).compactMap { activeOwnerSongID($0.id) }
        let onlineIDs: [Int64]
        if let number = identity.onlinePlaylistNumber {
            onlineIDs = account.music?.fullTrackIDs(number) ?? account.home?.cachedDetail(id: number)?.orderedTrackIDs ?? []
        } else {
            onlineIDs = []
        }
        let merged = Self.mergedUniqueSongIDs(visibleIDs, onlineIDs)
        return merged.isEmpty ? nil : merged
    }

    private func downloadedStateIDs(_ route: LibraryRoute) -> [Int64]? {
        if case .playlist(let id) = route, let current = currentPlaylistSongIDs(route), !current.isEmpty {
            let identity = PlaylistRouteIdentity(id)
            let hasFullOnlineIDs = identity.onlinePlaylistNumber.flatMap { account.music?.fullTrackIDs($0) }?.isEmpty == false
            if identity == .favorites || hasFullOnlineIDs || !container.playlistLibrary.onlineHasMore.contains(id) {
                return current
            }
            if let snapshot = collectionIDs(route) {
                return Self.mergedUniqueSongIDs(current, snapshot)
            }
            return current
        }
        if let ids = collectionIDs(route), !ids.isEmpty { return ids }
        if case .album(let id) = route, let albumID = Self.albumID(id),
           let albumSongs = account.artists?.albums[albumID]?.songs, !albumSongs.isEmpty {
            return albumSongs.map(\.id)
        }
        return localPlaylistIDs(route)
    }

    private func removalIDs(_ route: LibraryRoute) -> [Int64]? {
        if case .playlist(let id) = route {
            let identity = PlaylistRouteIdentity(id)
            if case .downloaded = identity { return collectionIDs(route) }
            let library = container.playlistLibrary
            if identity == .favorites {
                let current = currentPlaylistSongIDs(route) ?? []
                guard let music = account.music else { return current }
                let extra: [Int64]
                if music.hasCompleteLikes {
                    extra = []
                } else if let favorites = music.playlists.first(where: \.isFavorites),
                          let full = music.fullTrackIDs(favorites.id) {
                    extra = full
                } else if library.onlineHasMore.contains(id) || (music.isOffline && !library.hasReceivedPlaylistDetail(for: id)) {
                    extra = collectionIDs(route) ?? []
                } else {
                    extra = []
                }
                return Self.mergedUniqueSongIDs(current, extra).filter { music.knownFavorite(songID: $0) != false }
            }
            guard let number = identity.onlinePlaylistNumber else { return localPlaylistIDs(route) }
            // A complete ID list is authoritative even when only one page of metadata is visible.
            if let ids = account.music?.fullTrackIDs(number) {
                let local = library.onlinePreferences[id]?.localTracks?.compactMap { activeOwnerSongID($0.id) } ?? []
                return Self.mergedUniqueSongIDs(ids, local)
            }
            let songs = library.songs(in: id)
            let current = songs.compactMap { activeOwnerSongID($0.id) }
            if !library.onlineHasMore.contains(id), library.onlineErrors[id] == nil,
               !library.loadingPlaylistIDs.contains(id), songs.count >= (library.onlineTrackCounts[id] ?? 0),
               !songs.isEmpty || library.hasReceivedPlaylistDetail(for: id) || library.loadedOnlinePlaylistIDs.contains(id) {
                return current
            }
            if case .homePlaylist = identity, let detail = account.home?.cachedDetail(id: number) {
                if detail.orderedTrackIDs.count >= detail.playlist.trackCount { return detail.orderedTrackIDs }
                return Self.mergedUniqueSongIDs(current, detail.orderedTrackIDs, collectionIDs(route) ?? [])
            }
            return Self.mergedUniqueSongIDs(current, collectionIDs(route) ?? [])
        }
        var groups: [[Int64]] = []
        if let ids = collectionIDs(route) { groups.append(ids) }
        if let key = collectionKey(route), let store = account.downloads,
           key.hasPrefix("album:"), let id = Int64(key.dropFirst(6)), id > 0 {
            let ids = store.records.values.filter { $0.song.albumID == id }.map(\.songID)
            if !ids.isEmpty { groups.append(ids) }
        }
        let merged = Self.mergedUniqueSongIDs(groups)
        return merged.isEmpty ? nil : merged
    }

    static func mergedUniqueSongIDs(_ lists: [Int64]...) -> [Int64] {
        mergedUniqueSongIDs(lists)
    }

    static func mergedUniqueSongIDs(_ lists: [[Int64]]) -> [Int64] {
        var seen: Set<Int64> = []
        var result: [Int64] = []
        for list in lists {
            for id in list where seen.insert(id).inserted {
                result.append(id)
            }
        }
        return result
    }

    private func download(_ route: LibraryRoute) -> Bool {
        guard let store = account.downloads else { return false }
        if case .playlist(let playlist) = route, collectionKey(route) == nil, let ids = localPlaylistIDs(route), !ids.isEmpty {
            guard container.downloads.beginDownload() else { return true }
            enqueue(route: route, songIDs: ids) { try await store.enqueue(songIDs: ids, localPlaylistID: playlist) }
            return true
        }
        guard let key = collectionKey(route),
              let id = key.split(separator: ":").last.flatMap({ Int64($0) }) else { return false }
        guard container.downloads.beginDownload() else { return true }
        enqueue(route: route) {
            if key.hasPrefix("album:") { try await store.enqueueAlbum(id: id) }
            else { try await store.enqueuePlaylist(id: id) }
        }
        return true
    }

    private func enqueue(route: LibraryRoute? = nil, songIDs: [Int64]? = nil, _ operation: @escaping @MainActor () async throws -> Void) {
        guard let store = account.downloads else { return }
        if let error = store.storageRestoreError {
            container.toasts.show(.error(error))
            return
        }
        guard store.userID != nil else {
            if account.sessionOwnerID == nil { loginPresenter?.requestLoginForDownloadAction() }
            else { container.toasts.show(.error("正在准备下载，请稍后重试。")) }
            return
        }
        if let route, resolving[route] != nil { return }
        let id = UUID()
        let revision = store.sessionRevision
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if let route, self.resolving[route]?.id == id { self.resolving.removeValue(forKey: route) }
                self.publishStates()
            }
            do {
                try Task.checkCancellation()
                guard store.sessionRevision == revision else { return }
                try await operation()
            }
            catch is CancellationError { }
            catch {
                guard store.sessionRevision == revision, !Task.isCancelled else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
        if let route {
            resolving[route] = Preparation(id: id, songIDs: songIDs, task: task)
            publishStates()
        }
    }

    private func observePlaylists() {
        withObservationTracking {
            _ = container.songLibrary.onlineSongs
            _ = container.songLibrary.favoriteSongs
            _ = account.music?.likedIDs
            _ = account.artists?.albums
            _ = account.home?.detailsRevision
            _ = container.playlistLibrary.onlineHasMore
            for playlist in container.playlistLibrary.playlists where !playlist.isDownloadedSnapshot {
                _ = container.playlistLibrary.songs(in: playlist.id)
                if let number = PlaylistRouteIdentity(playlist.id).onlinePlaylistNumber {
                    _ = account.music?.fullTrackIDs(number)
                }
            }
            if let collections = account.downloads?.collections.values {
                for collection in collections where collection.kind == .playlist {
                    _ = account.home?.cachedDetail(id: collection.id)
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.publishStates()
                self?.observePlaylists()
            }
        }
    }

    struct ProgressIndex {
        struct Collection {
            let members: [Int64: Int]
            let sourceKey: String?
            var summary: LibraryDownloads.CollectionState
            var progressSum = 0.0

            init(members: [Int64: Int], totalCount: Int, isResolving: Bool, sourceKey: String? = nil) {
                self.members = members
                self.sourceKey = sourceKey
                summary = .init(totalCount: totalCount, completedCount: 0, activeCount: 0,
                                failedCount: 0, progress: 0, isResolving: isResolving)
            }

            mutating func adjust(from old: LibraryDownloads.SongState?, to new: LibraryDownloads.SongState?, count: Int) {
                let previous = Self.contribution(old), next = Self.contribution(new)
                summary.completedCount += count * (next.completed - previous.completed)
                summary.activeCount += count * (next.active - previous.active)
                summary.failedCount += count * (next.failed - previous.failed)
                progressSum += Double(count) * (next.progress - previous.progress)
                summary.progress = min(1, max(0, progressSum / Double(max(1, summary.totalCount))))
            }

            private static func contribution(_ state: LibraryDownloads.SongState?)
                -> (completed: Int, active: Int, failed: Int, progress: Double) {
                switch state {
                case .downloaded: (1, 0, 0, 1)
                case .finishing: (0, 1, 0, 1)
                case .downloading(let value): (0, 1, 0, min(1, max(0, value)))
                case .waiting, .queued: (0, 1, 0, 0)
                case .failed: (0, 0, 1, 0)
                case nil: (0, 0, 0, 0)
                }
            }
        }

        private var states: [Int64: LibraryDownloads.SongState] = [:]
        private var downloadedSongIDs: Set<Int64> = []
        private var ownedSources: [Int64: Set<String>] = [:]
        private var collections: [LibraryRoute: Collection] = [:]
        private var routesBySong: [Int64: [LibraryRoute: Int]] = [:]

        init(states: [Int64: LibraryDownloads.SongState] = [:],
             collections: [LibraryRoute: Collection] = [:],
             downloadedSongIDs: Set<Int64>? = nil,
             ownedSources: [Int64: Set<String>] = [:]) {
            self.states = states
            self.downloadedSongIDs = downloadedSongIDs ?? Set(states.compactMap { $0.value == .downloaded ? $0.key : nil })
            self.ownedSources = ownedSources
            self.collections = collections
            for (route, collection) in collections {
                for (songID, count) in collection.members {
                    routesBySong[songID, default: [:]][route] = count
                    let effective = Self.effectiveState(
                        for: collection.sourceKey,
                        raw: states[songID],
                        isDownloaded: self.downloadedSongIDs.contains(songID),
                        owners: ownedSources[songID]
                    )
                    self.collections[route]?.adjust(from: nil, to: effective, count: count)
                }
            }
        }

        private static func effectiveState(
            for sourceKey: String?,
            raw: LibraryDownloads.SongState?,
            isDownloaded: Bool,
            owners: Set<String>?
        ) -> LibraryDownloads.SongState? {
            guard let raw else { return nil }
            guard let sourceKey else { return raw }
            if raw == .downloaded && isDownloaded { return .downloaded }
            guard let owners, owners.contains(sourceKey) else { return nil }
            return raw
        }

        var values: [LibraryRoute: LibraryDownloads.CollectionState] { collections.mapValues(\.summary) }

        mutating func update(
            _ id: Int64,
            to new: LibraryDownloads.SongState?,
            isDownloadedOnDisk: Bool? = nil,
            ownedSources nextOwners: Set<String>? = nil
        ) -> [LibraryRoute: LibraryDownloads.CollectionState] {
            let old = states[id]
            let wasDownloaded = downloadedSongIDs.contains(id)
            let previousOwners = ownedSources[id]

            states[id] = new
            let nowDownloaded = isDownloadedOnDisk ?? (new == .downloaded)
            if nowDownloaded { downloadedSongIDs.insert(id) }
            else { downloadedSongIDs.remove(id) }
            if let nextOwners { ownedSources[id] = nextOwners }

            guard let routes = routesBySong[id] else { return [:] }
            var values: [LibraryRoute: LibraryDownloads.CollectionState] = [:]
            for (route, count) in routes {
                let sourceKey = collections[route]?.sourceKey
                let previousEffective = Self.effectiveState(
                    for: sourceKey,
                    raw: old,
                    isDownloaded: wasDownloaded,
                    owners: previousOwners
                )
                let nextEffective = Self.effectiveState(
                    for: sourceKey,
                    raw: new,
                    isDownloaded: nowDownloaded,
                    owners: ownedSources[id]
                )
                guard previousEffective != nextEffective else { continue }
                collections[route]?.adjust(from: previousEffective, to: nextEffective, count: count)
                values[route] = collections[route]?.summary
            }
            return values
        }
    }

    static func projectedState(_ state: NeteaseDownloadState) -> LibraryDownloads.SongState {
        switch state {
        case .queued: .queued
        case .waiting: .waiting
        case .downloading(let progress): .downloading(progress)
        case .processing: .downloaded
        case .downloaded: .downloaded
        case .failed(let message): .failed(message)
        }
    }

    private func publishProgress(_ id: Int64) {
        guard let store = account.downloads, let owner = store.userID, let state = store.states[id] else { return }
        let shown = Self.projectedState(store.presentationState(state))
        let canonicalID = OnlineSongIdentity.format(owner: owner, song: id)
        let isDownloaded = state == .downloaded || store.availableFileIDs.contains(id)
        let updatedCollections = progressIndex.update(
            id,
            to: shown,
            isDownloadedOnDisk: isDownloaded,
            ownedSources: store.ownedSources(for: id)
        )
        container.downloads.update(states: [canonicalID: shown], collections: updatedCollections)
    }

    private func publishStates() {
        guard let store = account.downloads else { return }
        let rawStates = store.states
        let states = rawStates.mapValues { Self.projectedState(store.presentationState($0)) }
        var values: [String: LibraryDownloads.SongState] = [:]
        var managed: Set<String> = []
        var collections: [LibraryRoute: ProgressIndex.Collection] = [:]
        for collection in store.collections.values {
            var members: [Int64: Int] = [:]
            for id in collection.orderedSongIDs { members[id, default: 0] += 1 }
            let routes: [LibraryRoute]
            if collection.kind == .album {
                routes = [.album("catalog:album:\(collection.id)")]
            } else {
                var playlistRoutes = ["netease-playlist:\(collection.ownerID):\(collection.id)",
                                      "downloaded:playlist:\(collection.id)", "home:playlist:\(collection.id)"].map(LibraryRoute.playlist)
                if let music = account.music, music.userID == collection.ownerID,
                   music.playlists.first(where: \.isFavorites)?.id == collection.id {
                    playlistRoutes.append(.playlist("favorites"))
                }
                routes = playlistRoutes
            }
            for route in routes {
                if collection.kind == .playlist, route == .playlist("home:playlist:\(collection.id)"),
                   let liveIDs = account.music?.fullTrackIDs(collection.id) ?? account.home?.cachedDetail(id: collection.id)?.orderedTrackIDs,
                   !liveIDs.isEmpty {
                    var liveMembers: [Int64: Int] = [:]
                    for id in liveIDs { liveMembers[id, default: 0] += 1 }
                    collections[route] = .init(members: liveMembers, totalCount: liveIDs.count,
                                               isResolving: resolving[route] != nil,
                                               sourceKey: collection.key)
                } else {
                    collections[route] = .init(members: members, totalCount: collection.orderedSongIDs.count,
                                               isResolving: resolving[route] != nil,
                                               sourceKey: collection.key)
                }
            }
        }
        if let favoritesCollection = livePlaylistCollection(
            for: .playlist("favorites"),
            songs: container.favorites,
            extraSongIDs: account.music?.likedIDs.sorted() ?? []
        ) {
            collections[.playlist("favorites")] = favoritesCollection
        }
        for playlist in container.playlistLibrary.playlists where !playlist.isDownloadedSnapshot && playlist.id != "favorites" {
            let route = LibraryRoute.playlist(playlist.id)
            let songs = container.playlistLibrary.songs(in: playlist.id)
            let onlineNumber = PlaylistRouteIdentity(playlist.id).onlinePlaylistNumber
            let extraIDs: [Int64]
            if let onlineNumber {
                if let fullIDs = account.music?.fullTrackIDs(onlineNumber), !fullIDs.isEmpty {
                    extraIDs = fullIDs
                } else if container.playlistLibrary.onlineHasMore.contains(playlist.id) {
                    extraIDs = collectionIDs(route) ?? []
                } else {
                    extraIDs = []
                }
            } else {
                extraIDs = []
            }
            guard let live = livePlaylistCollection(for: route, songs: songs, extraSongIDs: extraIDs) else {
                continue
            }
            collections[route] = live
            if let onlineNumber {
                let homeRoute = LibraryRoute.playlist("home:playlist:\(onlineNumber)")
                if collections[homeRoute] != nil {
                    collections[homeRoute] = livePlaylistCollection(for: homeRoute, songs: songs, extraSongIDs: extraIDs) ?? live
                }
            }
        }
        if let loadedAlbums = account.artists?.albums {
            for (albumID, detail) in loadedAlbums where !detail.songs.isEmpty {
                let route = LibraryRoute.album("catalog:album:\(albumID)")
                guard collections[route] == nil else { continue }
                var members: [Int64: Int] = [:]
                for track in detail.songs { members[track.id, default: 0] += 1 }
                collections[route] = .init(members: members, totalCount: detail.songs.count,
                                           isResolving: resolving[route] != nil,
                                           sourceKey: "album:\(albumID)")
            }
        }
        if let homeDetails = account.home?.cachedDetails {
            for (playlistID, detail) in homeDetails where !detail.orderedTrackIDs.isEmpty {
                let route = LibraryRoute.playlist("home:playlist:\(playlistID)")
                guard collections[route] == nil else { continue }
                var members: [Int64: Int] = [:]
                for trackID in detail.orderedTrackIDs { members[trackID, default: 0] += 1 }
                collections[route] = .init(members: members, totalCount: detail.orderedTrackIDs.count,
                                           isResolving: resolving[route] != nil,
                                           sourceKey: "playlist:\(playlistID)")
            }
        }
        for route in resolving.keys where collections[route] == nil {
            collections[route] = .init(members: [:], totalCount: 0, isResolving: true, sourceKey: sourceKey(for: route))
        }

        var individualIDs: Set<String> = []
        if let owner = store.userID {
            for record in store.records.values {
                managed.insert(OnlineSongIdentity.format(owner: owner, song: record.songID))
            }
            for (id, state) in states {
                let canonicalID = OnlineSongIdentity.format(owner: owner, song: id)
                values[canonicalID] = state
                managed.insert(canonicalID)
                individualIDs.insert(canonicalID)
            }
        }
        let downloadedSongIDs = store.availableFileIDs.union(rawStates.compactMap { $0.value == .downloaded ? $0.key : nil })
        let ownedSources = Dictionary(uniqueKeysWithValues: states.keys.map { ($0, store.ownedSources(for: $0)) })
        progressIndex = ProgressIndex(
            states: states,
            collections: collections,
            downloadedSongIDs: downloadedSongIDs,
            ownedSources: ownedSources
        )
        let summaries = progressIndex.values
        container.downloads.publish(states: values, managedSongIDs: managed, individualSongIDs: individualIDs)
        container.downloads.publishCollections(summaries)
    }

    private func livePlaylistCollection(for route: LibraryRoute,
                                        songs: [LibrarySongItem],
                                        extraSongIDs: [Int64] = []) -> ProgressIndex.Collection? {
        var members: [Int64: Int] = [:]
        var localSongIDs: [String] = []
        var seenOnline: Set<Int64> = []
        for song in songs {
            if let id = activeOwnerSongID(song.id) {
                members[id, default: 0] += 1
                seenOnline.insert(id)
            } else {
                localSongIDs.append(song.id)
            }
        }
        var totalCount = songs.count
        for id in extraSongIDs where seenOnline.insert(id).inserted {
            members[id, default: 0] += 1
            totalCount += 1
        }
        guard !members.isEmpty else { return nil }
        var collection = ProgressIndex.Collection(members: members, totalCount: totalCount,
                                                   isResolving: resolving[route] != nil,
                                                   sourceKey: sourceKey(for: route))
        for id in localSongIDs {
            collection.adjust(from: nil, to: container.downloads.state(of: id), count: 1)
        }
        return collection
    }
}

final class DownloadBackgroundDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        NeteaseDownloadTransport.handleEvents(identifier: identifier, completion: completionHandler)
    }
}
