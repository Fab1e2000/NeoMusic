import Observation
import SwiftUI

@MainActor
private struct AppSongFavoriteService: SongFavoriteHandling {
    weak var onlineLibrary: OnlineLibraryIntegration?

    func setOnlineSongFavorite(id: String, isFavorite: Bool) {
        onlineLibrary?.handleOnlineFavorite(id: id, liked: isFavorite)
    }
}

@MainActor
private struct AppRemotePlaybackResourceProvider: RemotePlaybackResourceProviding {
    weak var downloads: DownloadMusicIntegration?
    weak var onlineLibrary: OnlineLibraryIntegration?

    var supportsSingAlong: Bool {
        onlineLibrary?.supportsSingAlong == true
    }

    func resolveOfflineResource(for songID: String) -> PlaybackResource? {
        downloads?.resolveOfflinePlaybackResource(for: songID)
    }

    func resolveOnlineResource(for songID: String) async throws -> PlaybackResource {
        guard let onlineLibrary else { throw URLError(.userAuthenticationRequired) }
        return try await onlineLibrary.resolveOnlinePlaybackResource(for: songID)
    }

    func probeSingAlongAvailability(for songID: String) async -> Bool? {
        await onlineLibrary?.probeSingAlongAvailability(for: songID)
    }

    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
        try await onlineLibrary?.resolveSingAlongResource(for: songID, initialVocalLevel: initialVocalLevel)
    }
}

@MainActor
struct AppPlaybackReportingCoordinator: PlaybackReportingObserving {
    weak var playlistLibrary: PlaylistLibrary?
    weak var onlineLibrary: OnlineLibraryIntegration?
    weak var mediaSuggestions: MediaSuggestionsCoordinator?

    func playbackDidStartCollection(_ collection: PlaybackCollectionReference) {
        if let playlistLibrary {
            if collection.kind == .localPlaylist {
                playlistLibrary.markPlayed(collection.id)
            }
            if collection.kind == .onlinePlaylist, let owner = collection.ownerID {
                let id = collection.id.hasPrefix("netease-playlist:") ? collection.id : "netease-playlist:\(owner):\(collection.id)"
                playlistLibrary.markPlayed(id)
            }
        }
        mediaSuggestions?.recordCollectionPlaybackStarted(collection)
    }

    func playbackDidConfirm(song: LibrarySongItem, collection: PlaybackCollectionReference?, downloaded: Bool, quality: String?) {
        onlineLibrary?.recordPlaybackConfirmed(song: song, collection: collection, downloaded: downloaded, quality: quality)
    }

    func playbackDidFinish(_ event: NowPlayingModel.PlaybackReportingEvent) {
        onlineLibrary?.recordPlaybackFinished(event)
    }

    func playbackReportingDraftDidChange(_ event: NowPlayingModel.PlaybackReportingEvent?) {
        onlineLibrary?.recordReportingDraftChanged(event)
    }
}

@MainActor
extension OnlineServiceAssembly {
    static func make(
        container: AppContainer,
        downloads: DownloadMusicIntegration?,
        onlineLibrary: OnlineLibraryIntegration?,
        home: HomeMusicIntegration?,
        mediaSuggestions: MediaSuggestionsCoordinator? = nil
    ) -> OnlineServiceAssembly {
        let activeDownloads = downloads?.account.downloads != nil ? downloads : nil
        let activeOnline = onlineLibrary?.account.music != nil ? onlineLibrary : nil
        let bridge = OnlineBridge(
            downloads: activeDownloads?.makeManagedDownloadQuery(),
            collectionDownloads: activeDownloads?.makeCollectionDownloadCoordinator(),
            accountSongs: activeOnline?.makeAccountSongServices(),
            similarSongs: home?.makeSimilarSongPlayer()
        )
        let songFavorites: (any SongFavoriteHandling)? = activeOnline != nil
            ? AppSongFavoriteService(onlineLibrary: activeOnline)
            : nil
        let remoteResources: (any RemotePlaybackResourceProviding)? = (activeDownloads != nil || activeOnline != nil)
            ? AppRemotePlaybackResourceProvider(downloads: activeDownloads, onlineLibrary: activeOnline)
            : nil
        let reporting: (any PlaybackReportingObserving)? = AppPlaybackReportingCoordinator(
            playlistLibrary: container.playlistLibrary,
            onlineLibrary: activeOnline,
            mediaSuggestions: mediaSuggestions
        )
        return OnlineServiceAssembly(
            bridge: bridge,
            songFavorites: songFavorites,
            remotePlaybackResources: remoteResources,
            playlistOnline: activeOnline?.makePlaylistOnlineService(),
            playlistDownloads: activeDownloads?.makePlaylistDownloadHandler(),
            playbackContinuation: home?.makePlaybackContinuationProvider(),
            playbackReporting: reporting,
            downloadCommands: activeDownloads?.makeDownloadCommandHandler()
        )
    }
}

@MainActor
final class AppRuntime: DownloadLoginPresenting, OnlineLibraryPublicationObserving, SearchIntegrationCoordinating, SongLibraryObserving {
    static let shared = AppRuntime()

    let container: AppContainer
    let account: NeteaseAccount
    let onlineLibrary: OnlineLibraryIntegration
    var integration: OnlineLibraryIntegration { onlineLibrary }
    let artists: ArtistMusicIntegration
    let home: HomeMusicIntegration
    let search: SearchMusicIntegration
    let downloads: DownloadMusicIntegration
    let mediaSuggestions: MediaSuggestionsCoordinator
    private let widgetCoordinator: NowPlayingWidgetCoordinator
    private(set) var startupTask: Task<Void, Never>?
    private(set) var isLocalPlaybackReady = false
    private(set) var isOnlinePlaybackReady = false
    private var localReadinessWaiters: [CheckedContinuation<Void, Never>] = []
    private var onlineReadinessWaiters: [CheckedContinuation<Void, Never>] = []
    private var needsForegroundRefresh = false
    private var foregroundResumeTask: Task<Void, Never>?
    private var observingAccountSession = false
    private var recoveringMissingArtworkFiles: Set<URL> = []

    init(account: NeteaseAccount? = nil, container: AppContainer = .shared,
         widgetCoordinator: NowPlayingWidgetCoordinator = .shared,
         mediaSuggestions: MediaSuggestionsCoordinator = .shared) {
        #if DEBUG && targetEnvironment(simulator)
        let defaultAccount = DebugLaunchRouter.playbackTestAccount()
            ?? NeteaseAccount(client: NeteaseAccountClient(), credentialStore: NeteaseCredentialStore(),
                              avatarClient: NeteaseAvatarClient())
        #else
        let defaultAccount = NeteaseAccount(client: NeteaseAccountClient(), credentialStore: NeteaseCredentialStore(),
                                            avatarClient: NeteaseAvatarClient())
        #endif
        let account = account ?? defaultAccount
        self.account = account
        self.container = container
        self.widgetCoordinator = widgetCoordinator
        self.mediaSuggestions = mediaSuggestions
        onlineLibrary = OnlineLibraryIntegration(account: account, container: container)
        home = HomeMusicIntegration(account: account, container: container)
        artists = ArtistMusicIntegration(account: account, container: container)
        search = SearchMusicIntegration(account: account, container: container)
        let downloads = DownloadMusicIntegration(account: account, container: container)
        self.downloads = downloads
        observeAccountSessionIfNeeded()
    }

    func waitForLocalPlaybackReadiness() async {
        if isLocalPlaybackReady { return }
        await withCheckedContinuation { continuation in
            if isLocalPlaybackReady {
                continuation.resume()
            } else {
                localReadinessWaiters.append(continuation)
            }
        }
    }

    func waitForOnlinePlaybackReadiness() async {
        if isOnlinePlaybackReady { return }
        await withCheckedContinuation { continuation in
            if isOnlinePlaybackReady {
                continuation.resume()
            } else {
                onlineReadinessWaiters.append(continuation)
            }
        }
    }

    private func markLocalPlaybackReady() {
        guard !isLocalPlaybackReady else { return }
        isLocalPlaybackReady = true
        let waiters = localReadinessWaiters
        localReadinessWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func markOnlinePlaybackReady() {
        markLocalPlaybackReady()
        guard !isOnlinePlaybackReady else { return }
        isOnlinePlaybackReady = true
        let waiters = onlineReadinessWaiters
        onlineReadinessWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    var resolvedPlaybackAccountID: String? {
        guard !account.isLoggingOut else { return nil }
        if let owner = account.sessionOwnerID { return String(owner) }
        return account.profile.map { String($0.userID) }
    }

    func syncPlaybackAccountID() {
        let currentOwner = resolvedPlaybackAccountID
        if container.playbackAccountID != currentOwner {
            container.playbackAccountID = currentOwner
        }
        onlineLibrary.syncAccountWriter()
    }

    private func observeAccountSessionIfNeeded() {
        guard !observingAccountSession else {
            syncPlaybackAccountID()
            return
        }
        observingAccountSession = true
        observeAccountSession()
    }

    private func observeAccountSession() {
        withObservationTracking {
            _ = account.profile?.userID
            _ = account.hasRestored
            _ = account.isLoggingOut
            _ = account.isAuthenticating
            _ = account.validationState
            _ = account.music?.userID
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAccountSession() }
        }
        syncPlaybackAccountID()
    }

    private var servicesAssembled = false

    func requestLoginForDownloadAction() {
        home.showsLogin = true
    }

    func onlineLibraryDidPublish() {
        downloads.scheduleMetadataPublication()
        widgetCoordinator.scheduleRefresh(immediate: false)
        mediaSuggestions.scheduleRefresh(immediate: false)
    }

    func searchDidRequestNavigationPreparation(_ preview: LibraryNavigationPreview) {
        home.prepareNavigation(preview)
    }

    func searchDidPublishSongs() {
        downloads.scheduleMetadataPublication()
    }

    func songLibraryDidUpdateArtwork() {
        widgetCoordinator.scheduleRefresh(immediate: false)
        mediaSuggestions.scheduleRefresh(immediate: false)
    }

    /// Deterministically connects all store listeners and installs the complete immutable
    /// `OnlineServiceAssembly` into `AppContainer` in one atomic operation.
    private func assembleOnlineServices() {
        guard !servicesAssembled else { return }
        servicesAssembled = true
        downloads.setLoginPresenter(self)
        onlineLibrary.setPublicationObserver(self)
        search.setCoordinator(self)
        container.songLibrary.addObserver(self)

        downloads.connectStore()
        onlineLibrary.connectStore()
        home.connectStore()
        search.connect()
        artists.connect()

        let assembly = OnlineServiceAssembly.make(
            container: container,
            downloads: downloads,
            onlineLibrary: onlineLibrary,
            home: home,
            mediaSuggestions: mediaSuggestions
        )
        container.installOnlineServices(assembly)
        onlineLibrary.publish()
    }

    func start() {
        guard startupTask == nil else { return }
        observeAccountSessionIfNeeded()
        widgetCoordinator.attach(runtime: self)
        mediaSuggestions.attach(runtime: self)
        home.onMediaSuggestionsContentChanged = { [weak mediaSuggestions] in
            mediaSuggestions?.scheduleRefresh(immediate: false)
        }
        startupTask = Task { [self] in
            guard !Task.isCancelled else { return }
            let interval = PerformanceDiagnostics.begin("StartupRestore")
            defer { PerformanceDiagnostics.end("StartupRestore", interval) }
            assembleOnlineServices()
            ArtworkImagePipeline.onMissingLocalFile = { [weak self] url in
                self?.handleMissingLocalArtworkFile(url)
            }
            async let lyricsReady: Void = onlineLibrary.connectLyrics()
            async let online: Void = restoreInitialOnlineContent()
            await container.runtime.restoreCachedState()
            markLocalPlaybackReady()
            guard !Task.isCancelled else { return }
            await lyricsReady
            await online
            guard !Task.isCancelled else { return }
            await onlineLibrary.finishPendingPublication()
            await downloads.publishMetadataAsync()
            guard !Task.isCancelled else { return }
            if downloads.normalizeLegacyPersistence() {
                await downloads.publishMetadataAsync()
            }
            guard !Task.isCancelled else { return }
            completeRestoredPlayback()
            markOnlinePlaybackReady()
            widgetCoordinator.scheduleRefresh(immediate: true)
            mediaSuggestions.handleInitialRestoreCompleted()
            await prepareInitialLibraryArtwork()
            guard !Task.isCancelled else { return }
            container.runtime.completeInitialPresentation()

            async let scan: Void = container.runtime.refreshForInitialPresentation()
            async let remainingOnline: Void = restoreRemainingOnlineContent()
            await scan
            await remainingOnline
            guard !Task.isCancelled else { return }
            await onlineLibrary.finishPendingPublication()
            await downloads.finishPendingMetadataPublication()
            widgetCoordinator.scheduleRefresh(immediate: false)
            mediaSuggestions.updateUserContext()
            mediaSuggestions.scheduleRefresh(immediate: false)
        }
    }

    private lazy var cachedArtworkLoadAction = ArtworkLoadAction(
        handler: { [weak self] id in self?.requestArtwork(for: id) },
        resolve: { [weak self] id in await self?.resolveArtworkFile(for: id) },
        queueHandler: { [weak self] id, foreground in self?.requestQueueArtwork(for: id, foreground: foreground) },
        artistPortraits: artists.libraryPortraits,
        artworkProvider: LocalArtworkImages.provider
    )

    var artworkLoadAction: ArtworkLoadAction { cachedArtworkLoadAction }

    func requestArtwork(for id: String) {
        if let radarTheme = RadarPlaylistArtworkStore.theme(forDeferredArtworkID: id) {
            RadarPlaylistArtworkStore.prewarmCardFile(for: radarTheme)
            return
        }
        switch DeferredArtworkKey(rawValue: id)?.domain {
        case .music:
            onlineLibrary.requestArtwork(for: id)
        case .home:
            home.requestArtwork(for: id)
        case .artists:
            artists.requestArtwork(for: id)
        case .search:
            search.requestArtwork(for: id)
        case .libraryPlaylist, .homePlaylist, nil:
            break
        }
    }

    func resolveArtworkFile(for id: String, cachedOnly: Bool = false) async -> URL? {
        if let radarTheme = RadarPlaylistArtworkStore.theme(forDeferredArtworkID: id) {
            if cachedOnly { return RadarPlaylistArtworkStore.existingCardFileURL(for: radarTheme) }
            return await RadarPlaylistArtworkStore.ensureCardFile(for: radarTheme)
        }
        switch DeferredArtworkKey(rawValue: id)?.domain {
        case .music:
            return await onlineLibrary.resolveArtworkFile(for: id, cachedOnly: cachedOnly)
        case .libraryPlaylist:
            return await onlineLibrary.resolvePlaylistArtworkFile(for: id, cachedOnly: cachedOnly)
        case .home, .homePlaylist:
            return await home.resolveArtworkFile(for: id, cachedOnly: cachedOnly)
        case .artists:
            return await artists.resolveArtworkFile(for: id, cachedOnly: cachedOnly)
        case .search:
            return await search.resolveArtworkFile(for: id, cachedOnly: cachedOnly)
        case nil:
            return nil
        }
    }

    func requestQueueArtwork(for id: String, foreground: Bool) -> Task<Void, Never>? {
        if DeferredArtworkKey(rawValue: id)?.domain == .home {
            return home.requestQueueArtwork(for: id, foreground: foreground)
        }
        if foreground { requestArtwork(for: id) }
        return nil
    }

    func sceneDidChange(from previous: ScenePhase, to phase: ScenePhase) {
        guard startupTask != nil else { return }
        if phase == .background {
            needsForegroundRefresh = true
            foregroundResumeTask?.cancel()
            foregroundResumeTask = nil
            container.player.snapshotReportingDraftForBackground()
            container.player.saveQueueForBackground()
            container.playlistLibrary.saveForBackground()
            widgetCoordinator.scheduleRefresh(immediate: true)
            mediaSuggestions.scheduleRefresh(immediate: true)
            Task { await AlbumArtworkBackdropPreparer.shared.flush() }
            return
        }
        if phase == .active, needsForegroundRefresh, container.runtime.isInitialPresentationReady {
            needsForegroundRefresh = false
            account.music?.flushPendingPlaybackReports()
            retryCurrentPlaybackArtwork()
            foregroundResumeTask?.cancel()
            foregroundResumeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self, !Task.isCancelled else { return }
                let revalidation = Task { [weak self] in
                    await self?.account.revalidate(refreshHome: false)
                }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else {
                    revalidation.cancel()
                    return
                }
                await self.container.runtime.refresh()
                await revalidation.value
                guard !Task.isCancelled else { return }
                await self.onlineLibrary.restoreReferencedMetadata()
                self.retryCurrentPlaybackArtwork()
                if self.home.authenticatedOwnerID != nil {
                    await self.account.home?.refreshMissingDailyOnForeground()
                }
            }
        }
    }

    func completeRestoredPlayback() {
        guard startupTask?.isCancelled == false else { return }
        let owner: String?
        switch account.restoredPlaybackIdentity {
        case .pending:
            if container.runtime.completePureLocalPlaybackRestorationIfPossible(songs: container.allSongs) {
                widgetCoordinator.scheduleRefresh(immediate: false)
                return
            }
            PerformanceDiagnostics.restoration("player.waitingForIdentity")
            return
        case .signedOut: owner = nil
        case .signedIn(let value): owner = value
        }
        container.runtime.completeInitialPlaybackRestoration(ownerID: owner, songs: container.allSongs)
        widgetCoordinator.scheduleRefresh(immediate: false)
    }

    private func restoreInitialOnlineContent() async {
        guard !Task.isCancelled else { return }
        async let restoredDownloads: Void? = account.downloads?.restore()
        async let restoredAccount: Void = account.restoreCachedContent()
        _ = await restoredDownloads
        await restoredAccount
        guard !Task.isCancelled else { return }
        await account.resumeRestoredDownloads()
    }

    private func prepareInitialLibraryArtwork() async {
        let items = Array(container.pinned.prefix(6)) + Array(container.recentlyAdded.prefix(6))
        let covers = items.map { item in
            switch item.artistAvatar {
            case .portrait(let artwork), .album(let artwork, _): artwork
            case .missing, nil: item.artwork
            }
        }
        let identities = items.compactMap { item -> LibraryArtistIdentity? in
            guard case .libraryArtist(let identity) = item.route else { return nil }
            return identity
        }
        await LocalArtworkImages.prepareFirstShelf(covers, preparePortraits: { [artists] in
            await artists.prepareCachedLibraryPortraits(identities)
        }) { [self] id in
            await resolveArtworkFile(for: id, cachedOnly: true)
        }
    }

    private func retryCurrentPlaybackArtwork() {
        home.retryPlaybackArtworkIfNeeded()
        let player = container.player
        guard player.hasCurrent else { return }
        let indices = [player.currentIndex] + [player.nextPlaybackIndex].compactMap { $0 }
        var seen = Set<String>()
        for index in indices where player.occurrences.indices.contains(index) {
            let song = player.occurrences[index].song
            guard let id = song.artwork.loadID, seen.insert(id).inserted else { continue }
            if DeferredArtworkKey(rawValue: id)?.domain != .home {
                requestArtwork(for: id)
            }
        }
    }

    private func handleMissingLocalArtworkFile(_ url: URL) {
        let standardized = url.standardizedFileURL
        guard recoveringMissingArtworkFiles.insert(standardized).inserted else { return }
        Task { @MainActor [weak self] in
            defer { self?.recoveringMissingArtworkFiles.remove(standardized) }
            guard let self else { return }
            if self.home.handleMissingQueueArtworkFile(standardized) { return }
            if self.onlineLibrary.handleMissingQueueArtworkFile(standardized) { return }
            await self.onlineLibrary.restoreReferencedMetadata()
        }
    }

    private func restoreRemainingOnlineContent() async {
        await account.restoreHomeCachedContent()
        if !Task.isCancelled {
            await onlineLibrary.restoreReferencedMetadata()
        }
        guard !Task.isCancelled else { return }
        await account.revalidate()
        guard !Task.isCancelled else { return }
        retryCurrentPlaybackArtwork()
    }

}
