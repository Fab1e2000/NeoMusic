import SwiftUI

typealias OnlineMusicIntegration = OnlineLibraryIntegration

@MainActor
protocol OnlineLibraryPublicationObserving: AnyObject {
    func onlineLibraryDidPublish()
}

@MainActor
private struct OnlineAccountSongService: AccountSongServices {
    weak var integration: OnlineLibraryIntegration?

    func favoriteForAccountSong(_ song: LibrarySongItem) -> OnlineSongFavorite? {
        integration?.favoriteForAccountSong(song)
    }

    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool {
        integration?.shouldRetainSavedFavorite(for: song) ?? false
    }
}

@MainActor
private struct OnlineLibraryPlaylistService: PlaylistOnlineServing {
    weak var integration: OnlineLibraryIntegration?

    var showsOfflineTracks: Bool {
        integration?.account.music?.isOffline == true
    }

    var supportsRetry: Bool {
        integration?.account.music != nil
    }

    func localTrack(for songID: String) -> LibrarySongItem? {
        integration?.container.songLibrary.song(id: songID)
    }

    func completeAccountOrder(for playlistID: String) -> [String]? {
        integration?.completeAccountOrder(for: playlistID)
    }

    func loadOnlinePlaylist(id: String) async {
        await integration?.loadOnlinePlaylist(id: id)
    }

    func loadMoreOnlinePlaylist(id: String) async {
        await integration?.loadMoreOnlinePlaylist(id: id)
    }

    func completeOnlinePlaylist(id: String) async -> Bool {
        await integration?.completeOnlinePlaylist(id: id) ?? false
    }

    func retryOnline() async {
        await integration?.account.music?.refresh(force: true)
    }

    func unsubscribeOnlinePlaylist(id: String) {
        integration?.unsubscribeOnlinePlaylist(id: id)
    }
}

@MainActor
final class OnlineLibraryIntegration: LocalLibraryRuntimeObserving {
    let account: NeteaseAccount
    let container: AppContainer
    private weak var publicationObserver: (any OnlineLibraryPublicationObserving)?

    func setPublicationObserver(_ observer: (any OnlineLibraryPublicationObserving)?) {
        publicationObserver = observer
    }
    private struct Content: Equatable, Sendable {
        let owner: Int64
        let revision: UUID
        let playlists: [NeteaseMusicPlaylist]
        let songs: [Int64: NeteaseMusicSong]
        let tracks: [Int64: [Int64]]
        let liked: Set<Int64>
        let likedAt: [Int64: Date]
    }
    private var published: Content?
    private var artworkIndex = ArtworkReverseIndex<Int64, NeteaseMusicSong>()
    private var knownSessionRevisions: Set<String> = []
    private var knownRemoteToFile: [URL: URL] = [:]
    private var knownFileToRemote: [URL: URL] = [:]
    private let projectionCache = OnlineSongProjectionCache()
    private var publishTask: Task<Void, Never>?
    private let artworkBatcher = ArtworkUpdateBatcher()
    var editingPlaylistRoutes: Set<String> = []
    var defaultDraft = AccountPlaylistDraft()
    let trackEditsByDraft = NSMapTable<AccountPlaylistDraft, TrackEditHistory>.weakToStrongObjects()
    private var publishGeneration = 0

    final class TrackEditHistory {
        let revision: UUID
        var edits: [String: UnfinishedTrackEdit] = [:]

        init(revision: UUID) { self.revision = revision }
    }

    enum TrackEdit: Equatable {
        case add([String]), remove(String), order(original: [String], desired: [String])
    }

    struct UnfinishedTrackEdit {
        let request: TrackEdit
        var remainingRemote: NeteasePartialTrackWrite? = nil
        let remoteOrder: [Int64]
        let previousLocal: [PlaylistLocalTrack]
        let desiredLocal: [PlaylistLocalTrack]
        let addedCount: Int
        var conflicted = false
    }

    convenience init(account: NeteaseAccount) {
        self.init(account: account, container: .shared)
    }

    init(account: NeteaseAccount, container: AppContainer) {
        self.account = account
        self.container = container
        syncAccountWriter()
    }

    func syncAccountWriter() {
        let isSignedIn: Bool
        if account.isLoggingOut {
            isSignedIn = false
        } else if let owner = account.sessionOwnerID ?? account.profile?.userID {
            isSignedIn = account.music.map { $0.userID == owner } ?? true
        } else {
            isSignedIn = false
        }
        let target: (any AccountPlaylistWriting)? = isSignedIn ? self : nil
        if (container.playlistLibrary.accountWriter as AnyObject?) !== (target as AnyObject?) {
            container.playlistLibrary.accountWriter = target
        }
    }

    func localLibraryDidRestoreState() {
        publish()
    }

    var supportsSingAlong: Bool { account.music != nil }

    func makeAccountSongServices() -> any AccountSongServices {
        OnlineAccountSongService(integration: self)
    }

    func makePlaylistOnlineService() -> any PlaylistOnlineServing {
        OnlineLibraryPlaylistService(integration: self)
    }

    /// Connects NeteaseMusicStore callbacks and local-library restoration observation without mutating
    /// shared `AppContainer` service slots (bound atomically by `AppRuntime`).
    func connectStore() {
        guard let music = account.music else { return }
        let container = container
        music.onChange = { [weak self] in
            guard let self, let music = self.account.music else { return }
            self.syncAccountWriter()
            if self.published == nil && music.songs.count <= 250 { self.publish() } else { self.schedulePublish() }
        }
        music.onArtworkChange = { [weak self] in self?.scheduleArtworkPublish($0) }
        music.onSessionInvalidated = { [weak self] in
            self?.publishGeneration &+= 1
            self?.publishTask?.cancel()
            self?.publishTask = nil
            self?.artworkBatcher.cancel()
            self?.published = nil
            self?.artworkIndex.removeAll()
            self?.knownSessionRevisions.removeAll()
            self?.knownRemoteToFile.removeAll()
            self?.knownFileToRemote.removeAll()
            self?.projectionCache.removeAll()
            self?.defaultDraft = AccountPlaylistDraft()
            self?.syncAccountWriter()
            container.player.invalidateOnlinePlayback(ownerID: nil)
            container.songLibrary.replaceOnline([])
            container.playlistLibrary.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
            self?.publicationObserver?.onlineLibraryDidPublish()
        }
        music.onQualityChange = {
            container.player.reloadCurrentResource { message in
                container.toasts.show(.error("音质切换失败，继续使用原音源。\(message)"))
            }
        }
        music.onNetworkQualityChange = {
            container.player.reloadPreparedNextResource()
        }
        container.runtime.addObserver(self)
    }

    func favoriteForAccountSong(_ song: LibrarySongItem) -> OnlineSongFavorite? {
        if let identity = OnlineSongIdentity.parseOwnerAndSong(song.id) {
            return account.songFavorite(identity.songID, owner: Int64(identity.ownerID))
        }
        guard let id = container.downloadedOnlineSongID(for: song.id) else { return nil }
        return account.songFavorite(id, owner: account.profile?.userID)
    }

    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool {
        guard let identity = OnlineSongIdentity.parse(song.id),
              account.profile?.userID == identity.owner else { return false }
        return account.songFavorite(identity.song, owner: identity.owner) == nil
    }

    func completeAccountOrder(for route: String) -> [String]? {
        guard let music = account.music, let owner = music.userID,
              let id = Self.playlistID(route, music: music) else { return nil }
        return music.fullTrackIDs(id)?.map { OnlineSongIdentity.format(owner: owner, song: $0) }
    }

    func resolveOnlinePlaybackResource(for id: String) async throws -> PlaybackResource {
        guard let music = account.music, let parts = OnlineSongIdentity.parse(id), music.userID == parts.owner else {
            throw NeteaseAccountError.authenticationRequired
        }
        let stream = try await music.stream(songID: parts.song)
        if let cached = music.cachedStreamURL(owner: parts.owner, songID: parts.song, stream: stream) {
            return PlaybackResource(url: cached, quality: stream.quality.rawValue, songID: id,
                                    fileExtension: stream.fileExtension)
        }
        let attachments = music.playbackAttachments(owner: parts.owner, songID: parts.song, stream: stream,
                                                    autoMixEnabled: container.player.isAutoMixEnabled)
        return PlaybackResource(url: stream.url, expiresAt: stream.expiresAt, quality: stream.quality.rawValue,
                                autoMixSource: attachments.source, streamCache: attachments.cache,
                                fileExtension: stream.fileExtension)
    }

    func probeSingAlongAvailability(for id: String) async -> Bool? {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-uiTestSingAlong"), id == "PlaybackProbe.wav" {
            return true
        }
        #endif
        guard let music = account.music,
              let target = Self.resolveSingAlongTarget(
                  trackID: id,
                  music: music,
                  downloadedOnlineSongID: { self.container.downloadedOnlineSongID(for: $0) }
              ) else {
            return false
        }
        do {
            return try await music.probeAccompaniment(songID: target.songID) != nil
        } catch {
            // 网络波动或离线未命中缓存时返回 nil，避免误将曲目永久标为无伴奏。
            return nil
        }
    }

    func resolveSingAlongResource(for id: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-uiTestSingAlong"), id == "PlaybackProbe.wav" {
            let probe4ChURL = URL.temporaryDirectory
                .appending(path: "NeoMusicPlaybackUITest")
                .appending(path: "PlaybackProbe4Ch.wav")
            if FileManager.default.fileExists(atPath: probe4ChURL.path) {
                return PlaybackResource(
                    url: probe4ChURL,
                    songID: id,
                    disablesAutoMix: true,
                    channelMix: .fourChannelSingAlong(initialVocalLevel: initialVocalLevel)
                )
            }
        }
        #endif
        guard let music = account.music,
              let target = Self.resolveSingAlongTarget(
                  trackID: id,
                  music: music,
                  downloadedOnlineSongID: { self.container.downloadedOnlineSongID(for: $0) }
              ) else {
            return nil
        }
        guard let stream = try await music.probeAccompaniment(songID: target.songID) else {
            return nil
        }
        let channelMix: PlaybackChannelMix = .fourChannelSingAlong(initialVocalLevel: initialVocalLevel)
        if stream.url.isFileURL {
            return PlaybackResource(
                url: stream.url,
                quality: stream.quality.rawValue,
                songID: id,
                disablesAutoMix: true,
                channelMix: channelMix,
                fileExtension: stream.fileExtension
            )
        }
        if let cached = music.cachedStreamURL(owner: target.owner, songID: target.songID, stream: stream) {
            return PlaybackResource(
                url: cached,
                quality: stream.quality.rawValue,
                songID: id,
                disablesAutoMix: true,
                channelMix: channelMix,
                fileExtension: stream.fileExtension
            )
        }
        let cacheConfig = music.streamCacheConfiguration(owner: target.owner, songID: target.songID, stream: stream)
        return PlaybackResource(
            url: stream.url,
            expiresAt: stream.expiresAt,
            quality: stream.quality.rawValue,
            songID: id,
            streamCache: cacheConfig,
            disablesAutoMix: true,
            channelMix: channelMix,
            fileExtension: stream.fileExtension
        )
    }

    func recordPlaybackConfirmed(song: LibrarySongItem, collection: PlaybackCollectionReference?) {
        guard let music = account.music,
              let target = Self.resolveReportingTarget(song, collection: collection, account: account, container: container) else { return }
        music.recordPlaybackStart(ownerID: target.ownerID, songID: target.songID, sourceID: target.sourceID)
    }

    func recordPlaybackFinished(_ event: NowPlayingModel.PlaybackReportingEvent) {
        guard let music = account.music,
              let target = Self.resolveReportingTarget(event.song, collection: event.collection, account: account, container: container) else { return }
        music.recordPlaybackDuration(
            ownerID: target.ownerID,
            songID: target.songID,
            sourceID: target.sourceID,
            sourceType: target.sourceType,
            seconds: event.playedSeconds,
            endReason: Self.neteaseEndReason(event.endReason),
            downloaded: event.isDownloaded
        )
    }

    func recordReportingDraftChanged(_ event: NowPlayingModel.PlaybackReportingEvent?) {
        guard let music = account.music else { return }
        guard let event else {
            music.clearPlaybackReportDraft()
            return
        }
        guard let target = Self.resolveReportingTarget(event.song, collection: event.collection, account: account, container: container) else {
            music.clearPlaybackReportDraft()
            return
        }
        music.savePlaybackReportDraft(
            ownerID: target.ownerID,
            songID: target.songID,
            sourceID: target.sourceID,
            sourceType: target.sourceType,
            seconds: event.playedSeconds,
            downloaded: event.isDownloaded
        )
    }

    func handleOnlineFavorite(id: String, liked: Bool) {
        guard let music = account.music, let parts = OnlineSongIdentity.parse(id),
              account.restoredPlaybackIdentity == .signedIn(String(parts.owner)) else {
            if LibraryNetworkAccess.allowOnlineAction() { container.toasts.show(.error("请登录原网易云账号后重试")) }
            return
        }
        let revision = music.sessionRevision
        OnlineFavoriteAction.perform(music: music, revision: revision, songID: parts.song,
            liked: liked, toasts: container.toasts, isCurrent: { self.account.restoredPlaybackIdentity == .signedIn(String(parts.owner)) })
    }

    func loadOnlinePlaylist(id: String) async {
        guard let music = account.music, let playlistID = Self.playlistID(id, music: music) else { return }
        let revision = music.sessionRevision
        await restoreHomePlaylist(playlistID, music: music, revision: revision)
        guard revision == music.sessionRevision, !Task.isCancelled else { return }
        await music.loadPlaylist(id: playlistID)
        guard revision == music.sessionRevision else { return }
        await publishAsync()
    }

    func loadMoreOnlinePlaylist(id: String) async {
        guard let music = account.music, let playlistID = Self.playlistID(id, music: music) else { return }
        let revision = music.sessionRevision
        await restoreHomePlaylist(playlistID, music: music, revision: revision)
        guard revision == music.sessionRevision, !Task.isCancelled else { return }
        await music.loadMorePlaylist(id: playlistID)
        guard revision == music.sessionRevision else { return }
        await publishAsync()
    }

    func completeOnlinePlaylist(id: String) async -> Bool {
        guard let music = account.music else { return false }
        guard let playlistID = Self.playlistID(id, music: music) else { return id == "favorites" }
        let revision = music.sessionRevision
        await restoreHomePlaylist(playlistID, music: music, revision: revision)
        guard revision == music.sessionRevision, !Task.isCancelled else { return false }
        let complete = await music.completePlaylist(id: playlistID)
        guard revision == music.sessionRevision, !Task.isCancelled else { return false }
        await publishAsync()
        return complete
    }

    func unsubscribeOnlinePlaylist(id: String) {
        changePlaylistCollection(id, subscribed: false)
    }

    private func restoreHomePlaylist(_ id: Int64, music: NeteaseMusicStore, revision: UUID) async {
        guard music.playlistTracks[id] == nil, !music.playlists.contains(where: { $0.id == id }),
              let owner = music.userID, account.profile?.userID == owner,
              let home = account.home, home.userID == owner else { return }
        let homeRevision = home.sessionRevision
        guard let detail = try? await home.restoreCachedDetail(id: id),
              revision == music.sessionRevision, homeRevision == home.sessionRevision,
              home.userID == owner, account.profile?.userID == owner, !Task.isCancelled else { return }
        music.adoptCachedPlaylist(detail, ownerID: owner, revision: revision)
    }

    func restoreReferencedMetadata() async {
        await restoreReferencedMetadata(player: container.player, playlistLibrary: container.playlistLibrary)
    }

    @concurrent
    private static func missingFileSongIDs(_ candidates: [(songID: Int64, path: String)]) async -> Set<Int64> {
        var missing = Set<Int64>()
        let manager = FileManager.default
        for item in candidates {
            if !manager.fileExists(atPath: item.path) {
                missing.insert(item.songID)
            }
        }
        return missing
    }

    func restoreReferencedMetadata(player: NowPlayingModel, playlistLibrary: PlaylistLibrary) async {
        guard let music = account.music, let owner = music.userID, account.profile?.userID == owner,
              !Task.isCancelled else { return }
        knownSessionRevisions.insert(music.sessionRevision.uuidString)
        let activeHome = account.home?.userID == owner ? account.home : nil
        let activeArtists = account.artists?.userID == owner ? account.artists : nil
        let referenced = ReferencedLibrarySongs.collect(player: player, playlists: playlistLibrary)
        var ids = Set<Int64>()
        var fileChecks: [(songID: Int64, path: String)] = []
        for item in referenced {
            guard let identity = OnlineSongIdentity.parse(item.id), identity.owner == owner else { continue }
            if item.unavailabilityReason != nil {
                ids.insert(identity.song)
            } else if item.artworkData == nil {
                let coverURL: URL?
                if let url = item.artworkURL { coverURL = url }
                else if case .file(let url) = item.artwork { coverURL = url }
                else { coverURL = nil }
                if let coverURL {
                    if coverURL.isFileURL {
                        fileChecks.append((identity.song, coverURL.path))
                    } else {
                        ids.insert(identity.song)
                    }
                } else {
                    ids.insert(identity.song)
                }
            }
        }
        if !fileChecks.isEmpty {
            let missingFiles = await Self.missingFileSongIDs(fileChecks)
            guard !Task.isCancelled else { return }
            ids.formUnion(missingFiles)
        }
        guard !ids.isEmpty else { return }
        let musicRevision = music.sessionRevision
        let homeRevision = activeHome?.sessionRevision
        let artistRevision = activeArtists?.sessionRevision
        async let librarySongs = music.restoreCachedSongs(ids: ids)
        async let homeSongs = activeHome?.restoreCachedSongs(ids: ids)
        async let artistSongs = activeArtists?.restoreCachedSongs(ids: ids)
        let recovered = await (librarySongs, homeSongs, artistSongs)
        guard musicRevision == music.sessionRevision, music.userID == owner,
              account.profile?.userID == owner, !Task.isCancelled else { return }
        let validHomeSongs = (activeHome != nil && homeRevision == activeHome?.sessionRevision && activeHome?.userID == owner)
            ? (recovered.1 ?? []) : []
        let validArtistSongs = (activeArtists != nil && artistRevision == activeArtists?.sessionRevision && activeArtists?.userID == owner)
            ? (recovered.2 ?? []) : []
        var recoveredByID: [Int64: NeteaseMusicSong] = [:]
        for value in recovered.0 + validHomeSongs + validArtistSongs where !value.unavailable {
            if recoveredByID[value.id] == nil || recoveredByID[value.id]?.artworkURL == nil {
                recoveredByID[value.id] = value
            }
        }
        let unresolved = ids.filter { recoveredByID[$0]?.artworkURL == nil }
        if !unresolved.isEmpty {
            let resolved = await music.resolveReferencedSongs(ids: unresolved)
            guard musicRevision == music.sessionRevision, music.userID == owner,
                  account.profile?.userID == owner, !Task.isCancelled else { return }
            for value in resolved { recoveredByID[value.id] = value }
        }
        guard !recoveredByID.isEmpty else { return }
        let currentReferences = ReferencedLibrarySongs.collect(player: player, playlists: playlistLibrary)
        let currentIDs = Set(currentReferences.filter { $0.onlineOwnerID == String(owner) }.compactMap(\.onlineSongID))
        let values = recoveredByID.values.filter { currentIDs.contains($0.id) }
        guard !values.isEmpty else { return }
        artworkIndex.merge(values, retaining: currentIDs.union(music.songs.keys), id: \.id, url: \.artworkURL)
        var merged = Dictionary((container.allSongs + currentReferences).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for value in values {
            let id = OnlineSongIdentity.format(owner: owner, song: value.id)
            merged[id] = song(value, owner: owner, music: music).retainingArtwork(from: merged[id])
        }
        let songs = Array(merged.values)
        player.reconcileAvailability(songs: songs)
        playlistLibrary.reconcileOnlineSongs(songs)
        player.saveQueue()
        if player.hasCurrent {
            let adjacent = Set([player.current.onlineSongID, player.previous?.onlineSongID, player.next?.onlineSongID].compactMap { $0 })
            let adjacentURLs = values.filter { adjacent.contains($0.id) }.compactMap(\.artworkURL)
            if !adjacentURLs.isEmpty {
                music.requestArtwork(adjacentURLs)
            }
        }
    }

    static func resolveAMLLFallbackIfNeeded(
        songID: Int64,
        baseDocument: LyricsDocument,
        neteaseTranslation: String = "",
        enabled: Bool,
        client: AMLLLyricsClient = .shared,
        isOffline: Bool = false
    ) async -> LyricsDocument {
        // Priority 1: Official NetEase word-by-word lyrics always win.
        if baseDocument.hasWordTimings { return baseDocument }
        guard enabled else { return baseDocument }
        // Priority 2: Community AMLL word-by-word lyrics when available.
        guard var amll = await client.wordTimedLyrics(songID: songID, cachedOnly: isOffline),
              amll.hasWordTimings else {
            // Priority 3: Fall back to ordinary NetEase lyrics.
            return baseDocument
        }
        if !amll.hasTranslation {
            let translationLines: [LyricsLine]
            if !neteaseTranslation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                translationLines = LyricsDocument.parse(neteaseTranslation).lines
            } else {
                translationLines = baseDocument.lines.enumerated().compactMap { index, line in
                    let trimmed = line.translation.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return LyricsLine(id: index, time: line.time, text: trimmed)
                }
            }
            if !translationLines.isEmpty {
                amll.lines = LyricsDocument.attachTranslations(amll.lines, from: translationLines, toleranceMS: 600)
            }
        }
        return amll
    }

    func connectLyrics() async {
        guard let music = account.music else { return }
        let downloads = account.downloads
        await container.referenceLibrary.reader.configureRemoteLyrics { [weak music, weak downloads] id in
            try Task.checkCancellation()
            guard let parts = OnlineSongIdentity.parse(id) else {
                throw NeteaseAccountError.authenticationRequired
            }
            let amllEnabled = UserDefaults.standard.bool(forKey: AppDefaultsKey.amllLyricsEnabled)
            if let file = downloads?.lyricsURL(songID: parts.song),
               let lyrics = try? await LyricsReader.loadDownloadedFile(file) {
                return await Self.resolveAMLLFallbackIfNeeded(
                    songID: parts.song,
                    baseDocument: lyrics,
                    enabled: amllEnabled,
                    isOffline: music?.isOffline ?? false
                )
            }
            try Task.checkCancellation()
            guard let music, music.userID == parts.owner else {
                throw NeteaseAccountError.authenticationRequired
            }
            let revision = music.sessionRevision
            let lyrics = try await music.lyrics(songID: parts.song)
            let document = try await LyricsDocument.onlineLyrics(original: lyrics.original, translation: lyrics.translation)
            guard revision == music.sessionRevision else { throw CancellationError() }
            let resolved = await Self.resolveAMLLFallbackIfNeeded(
                songID: parts.song,
                baseDocument: document,
                neteaseTranslation: lyrics.translation,
                enabled: amllEnabled,
                isOffline: music.isOffline
            )
            guard revision == music.sessionRevision else { throw CancellationError() }
            return resolved
        }
    }

    @discardableResult
    static func changePlaylistSubscription(_ id: String,
                                           subscribed: Bool,
                                           account: NeteaseAccount,
                                           container: AppContainer = .shared,
                                           onSubscribedChanged: (@MainActor () -> Void)? = nil) -> Bool {
        guard let music = account.music, let owner = music.userID, account.profile?.userID == owner else {
            return false
        }
        let playlistID: Int64?
        switch PlaylistRouteIdentity(id) {
        case .account(let ownerID, let number) where Int64(ownerID) == owner:
            playlistID = number
        case .homePlaylist(let number):
            playlistID = number
        default:
            playlistID = nil
        }
        guard let playlistID else { return false }
        guard LibraryNetworkAccess.allowOnlineAction() else { return true }
        LibraryHaptics.success()
        let revision = music.sessionRevision
        Task {
            guard revision == music.sessionRevision, music.userID == owner, account.profile?.userID == owner else { return }
            do {
                try await music.setPlaylistSubscribed(id: playlistID, subscribed: subscribed)
                guard revision == music.sessionRevision, music.userID == owner,
                      account.profile?.userID == owner else { return }
                if !subscribed, music.playlists.contains(where: { $0.id == playlistID && $0.isSubscribed == true }) == false {
                    container.playlistLibrary.releaseRetainedOnlinePlaylist(PlaylistRouteIdentity.accountID(owner: owner, playlistID: playlistID))
                }
                onSubscribedChanged?()
            } catch is CancellationError { }
            catch {
                guard revision == music.sessionRevision, music.userID == owner,
                      account.profile?.userID == owner else { return }
                container.toasts.show(.error(error.localizedDescription))
            }
        }
        return true
    }

    private func changePlaylistCollection(_ id: String, subscribed: Bool) {
        if !Self.changePlaylistSubscription(id, subscribed: subscribed, account: account, container: container),
           LibraryNetworkAccess.allowOnlineAction() {
            container.toasts.show(.error("请登录原网易云账号后重试"))
        }
    }

    private static func neteaseEndReason(_ reason: NowPlayingModel.PlaybackReportingEndReason) -> NeteasePlaybackReportEndReason {
        switch reason {
        case .playend: .playend
        case .ui: .ui
        case .interrupt: .interrupt
        }
    }

    private static func resolveSingAlongTarget(
        trackID: String,
        music: NeteaseMusicStore,
        downloadedOnlineSongID: ((String) -> Int64?)?
    ) -> (owner: Int64, songID: Int64)? {
        guard let owner = music.userID else { return nil }
        if let parts = OnlineSongIdentity.parse(trackID), parts.owner == owner {
            return (owner, parts.song)
        }
        if let downloadedID = downloadedOnlineSongID?(trackID), downloadedID > 0 {
            return (owner, downloadedID)
        }
        return nil
    }

    private static func resolveReportingTarget(_ song: LibrarySongItem,
                                               collection: PlaybackCollectionReference?,
                                               account: NeteaseAccount,
                                               container: AppContainer) -> (ownerID: String, songID: Int64, sourceID: Int64?, sourceType: NeteasePlaybackReportSource)? {
        let activeOwner = account.profile.map { String($0.userID) }
        let ownerID: String
        let songID: Int64
        if let parsed = OnlineSongIdentity.parseOwnerAndSong(song.id) {
            ownerID = parsed.ownerID
            songID = parsed.songID
        } else if let activeOwner, let downloadedID = container.downloadedOnlineSongID(for: song.id), downloadedID > 0 {
            ownerID = activeOwner
            songID = downloadedID
        } else {
            return nil
        }
        guard songID > 0, account.restoredPlaybackIdentity == .signedIn(ownerID) else { return nil }
        let playlistSourceID: Int64? = {
            guard let collection, collection.kind == .onlinePlaylist,
                  collection.ownerID == nil || collection.ownerID == ownerID else { return nil }
            if let direct = Int64(collection.id), direct > 0 { return direct }
            if let tail = collection.id.split(separator: ":").last, let parsed = Int64(tail), parsed > 0 { return parsed }
            return nil
        }()
        if let playlistSourceID {
            return (ownerID, songID, playlistSourceID, .list)
        }
        if collection?.kind == .favorites {
            let favoritesPlaylistID = account.music.flatMap { Self.playlistID("favorites", music: $0) }
            return (ownerID, songID, favoritesPlaylistID, .list)
        }
        if collection?.kind == .daily {
            return (ownerID, songID, nil, .list)
        }
        if let albumID = song.onlineAlbumID, albumID > 0 {
            return (ownerID, songID, albumID, .album)
        }
        return (ownerID, songID, nil, .list)
    }

    static func playlistID(_ id: String, music: NeteaseMusicStore) -> Int64? {
        switch PlaylistRouteIdentity(id) {
        case .favorites:
            return music.playlists.first(where: \.isFavorites)?.id
        case .account(let ownerID, let playlistID) where Int64(ownerID) == music.userID:
            return playlistID
        default:
            return nil
        }
    }

    private enum PublicationPlan: Sendable {
        case unchanged
        case favoriteDelta(content: Content, changedIDs: [Int64], favoriteOrder: [Int64], uniqueArtworkURLs: [URL])
        case full(content: Content, order: [Int64], artworkIndex: ArtworkReverseIndex<Int64, NeteaseMusicSong>,
                  ownerChanged: Bool, removedProjectedIDs: [Int64], uniqueArtworkURLs: [URL])
    }

    private func schedulePublish() {
        publishTask?.cancel()
        publishGeneration &+= 1
        let generation = publishGeneration
        publishTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.publishGeneration == generation else { return }
            await self.runOffMainPublish(generation: generation, music: self.account.music)
            if self.publishGeneration == generation { self.publishTask = nil }
        }
    }

    func finishPendingPublication() async {
        while let task = publishTask, !Task.isCancelled {
            await task.value
        }
    }

    private func publishAsync() async {
        publishTask?.cancel()
        publishTask = nil
        publishGeneration &+= 1
        let generation = publishGeneration
        await runOffMainPublish(generation: generation, music: account.music)
    }

    private func runOffMainPublish(generation: Int, music: NeteaseMusicStore?) async {
        syncAccountWriter()
        guard container.runtime.isInitialLibraryReady else { return }
        guard let music else { return }
        if container.playlistLibrary.onlineStatus != music.error { container.playlistLibrary.onlineStatus = music.error }
        if container.playlistLibrary.isRefreshingOnline != music.isLoading { container.playlistLibrary.isRefreshingOnline = music.isLoading }
        guard let owner = music.userID else {
            applySignedOutState()
            return
        }
        let ownerID = String(owner)
        let revision = music.sessionRevision
        container.player.restoreOnlineIdentity(ownerID: ownerID)
        let content = Content(owner: owner, revision: revision, playlists: music.playlists, songs: music.songs,
                              tracks: music.playlistTracks, liked: music.likedIDs, likedAt: music.likedAt)
        let previous = published
        let referenced = ReferencedLibrarySongs.collect(player: container.player, playlists: container.playlistLibrary)
        let referencedIDs = Set(referenced.filter { $0.onlineOwnerID == ownerID }.compactMap(\.onlineSongID))
        let existingIndex = (previous?.owner == owner) ? artworkIndex : ArtworkReverseIndex<Int64, NeteaseMusicSong>()
        let existingProjectedKeys = (previous?.owner == owner) ? Set(projectionCache.keys) : []
        let plan = await Task.detached(priority: .userInitiated) {
            Self.preparePublicationPlan(previous: previous, content: content,
                                        existingIndex: existingIndex,
                                        referencedIDs: referencedIDs,
                                        existingProjectedKeys: existingProjectedKeys)
        }.value
        guard !Task.isCancelled, publishGeneration == generation,
              let currentMusic = account.music, currentMusic.sessionRevision == revision,
              currentMusic.userID == owner, account.profile?.userID == owner,
              container.runtime.isInitialLibraryReady else { return }
        applyPublicationPlan(plan, owner: owner, music: currentMusic)
    }

    func publish() {
        syncAccountWriter()
        publishTask?.cancel()
        publishTask = nil
        publishGeneration &+= 1
        guard container.runtime.isInitialLibraryReady else { return }
        guard let music = account.music else { return }
        if container.playlistLibrary.onlineStatus != music.error { container.playlistLibrary.onlineStatus = music.error }
        if container.playlistLibrary.isRefreshingOnline != music.isLoading { container.playlistLibrary.isRefreshingOnline = music.isLoading }
        guard let owner = music.userID else {
            applySignedOutState()
            return
        }
        let ownerID = String(owner)
        container.player.restoreOnlineIdentity(ownerID: ownerID)
        let content = Content(owner: owner, revision: music.sessionRevision, playlists: music.playlists, songs: music.songs,
                              tracks: music.playlistTracks, liked: music.likedIDs, likedAt: music.likedAt)
        let referenced = ReferencedLibrarySongs.collect(player: container.player, playlists: container.playlistLibrary)
        let referencedIDs = Set(referenced.filter { $0.onlineOwnerID == ownerID }.compactMap(\.onlineSongID))
        let existingIndex = (published?.owner == owner) ? artworkIndex : ArtworkReverseIndex<Int64, NeteaseMusicSong>()
        let existingProjectedKeys = (published?.owner == owner) ? Set(projectionCache.keys) : []
        let plan = Self.preparePublicationPlan(previous: published, content: content,
                                               existingIndex: existingIndex,
                                               referencedIDs: referencedIDs,
                                               existingProjectedKeys: existingProjectedKeys)
        applyPublicationPlan(plan, owner: owner, music: music)
    }

    private func applySignedOutState() {
        syncAccountWriter()
        var notifiedChange = false
        defer { if notifiedChange { publicationObserver?.onlineLibraryDidPublish() } }
        if published != nil || projectionCache.count > 0 { notifiedChange = true }
        published = nil
        artworkIndex.removeAll()
        knownSessionRevisions.removeAll()
        knownRemoteToFile.removeAll()
        knownFileToRemote.removeAll()
        projectionCache.removeAll()
        container.songLibrary.replaceOnline([])
        container.playlistLibrary.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
    }

    nonisolated private static func preparePublicationPlan(previous: Content?,
                                                           content: Content,
                                                           existingIndex: ArtworkReverseIndex<Int64, NeteaseMusicSong>,
                                                           referencedIDs: Set<Int64>,
                                                           existingProjectedKeys: Set<Int64>) -> PublicationPlan {
        if let previous, previous == content {
            return .unchanged
        }
        if let previous, Self.isFavoriteOnlyChange(from: previous, to: content) {
            let changed = previous.liked.symmetricDifference(content.liked).union(
                Set(previous.likedAt.keys).union(content.likedAt.keys).filter { previous.likedAt[$0] != content.likedAt[$0] }
            )
            let favoritesOrder = content.playlists.first(where: \.isFavorites).flatMap { content.tracks[$0.id] } ?? []
            var urls = Set<URL>()
            for id in changed {
                if let url = content.songs[id]?.artworkURL { urls.insert(url) }
            }
            return .favoriteDelta(content: content, changedIDs: Array(changed),
                                  favoriteOrder: favoritesOrder, uniqueArtworkURLs: Array(urls))
        }
        let ownerChanged = previous?.owner != content.owner
        let allValues = Array(content.songs.values)
        var nextIndex = ownerChanged ? ArtworkReverseIndex<Int64, NeteaseMusicSong>() : existingIndex
        nextIndex.merge(allValues, retaining: referencedIDs, id: \.id, url: \.artworkURL)
        let favoritesID = content.playlists.first(where: \.isFavorites)?.id
        let favoritesOrder = favoritesID.flatMap { content.tracks[$0] } ?? []
        var seen = Set<Int64>()
        seen.reserveCapacity(content.songs.count)
        var order: [Int64] = []
        order.reserveCapacity(content.songs.count)
        for id in favoritesOrder where seen.insert(id).inserted { order.append(id) }
        for id in content.songs.keys.sorted() where seen.insert(id).inserted { order.append(id) }

        let removed = ownerChanged ? [] : Array(existingProjectedKeys.filter { content.songs[$0] == nil })
        var urls = Set<URL>(nextIndex.uniqueURLs)
        for playlist in content.playlists {
            if let url = playlist.artworkURL { urls.insert(url) }
        }
        return .full(content: content, order: order, artworkIndex: nextIndex,
                     ownerChanged: ownerChanged, removedProjectedIDs: removed, uniqueArtworkURLs: Array(urls))
    }

    private func applyPublicationPlan(_ plan: PublicationPlan, owner: Int64, music: NeteaseMusicStore) {
        var notifiedChange = false
        defer { if notifiedChange { publicationObserver?.onlineLibraryDidPublish() } }
        let ownerID = String(owner)
        switch plan {
        case .unchanged:
            break
        case .favoriteDelta(let content, let changedIDs, let favoriteOrder, let uniqueArtworkURLs):
            let cachedCovers = Dictionary(uniqueArtworkURLs.compactMap { remote in
                music.cachedArtworkURL(remote).map { (remote, $0) }
            }, uniquingKeysWith: { first, _ in first })
            var replacements: [String: LibrarySongItem] = [:]
            replacements.reserveCapacity(changedIDs.count)
            for id in changedIDs {
                if let value = music.songs[id] {
                    let item = projectedSong(value, owner: owner, music: music, cachedCovers: cachedCovers)
                    replacements[item.id] = item
                }
            }
            container.songLibrary.updateOnlineFavorites(replacements, order: favoriteOrder.map { OnlineSongIdentity.format(owner: owner, song: $0) })
            container.playlistLibrary.updateSongFavorites(replacements)
            container.player.reconcileAvailability(songForID: container.runtime.visibleSong(id:))
            published = content
            notifiedChange = true
        case .full(let content, let order, let nextArtworkIndex, let ownerChanged, let removedProjectedIDs, let uniqueArtworkURLs):
            if ownerChanged {
                artworkIndex.removeAll()
                knownSessionRevisions.removeAll()
                knownRemoteToFile.removeAll()
                knownFileToRemote.removeAll()
                projectionCache.removeAll()
            }
            knownSessionRevisions.insert(music.sessionRevision.uuidString)
            published = content
            notifiedChange = true
            artworkIndex = nextArtworkIndex
            for key in removedProjectedIDs { projectionCache.removeValue(forKey: key) }

            let cachedCovers = Dictionary(uniqueArtworkURLs.compactMap { remote in
                music.cachedArtworkURL(remote).map { (remote, $0) }
            }, uniquingKeysWith: { first, _ in first })

            var songs: [LibrarySongItem] = []
            songs.reserveCapacity(order.count)
            var byID: [String: LibrarySongItem] = [:]
            byID.reserveCapacity(order.count)
            for id in order {
                guard let value = music.songs[id] else { continue }
                let item = projectedSong(value, owner: owner, music: music, cachedCovers: cachedCovers)
                songs.append(item)
                byID[item.id] = item
            }

            let songsChanged = container.songLibrary.replaceOnline(songs)
            let playlists = music.playlists.filter { !$0.isFavorites }.enumerated().map { index, value in
                let category = account.home?.officialPlaylistCategory(id: value.id)
                let radarCover = value.creatorID == owner
                    ? nil
                    : RadarPlaylistTheme.match(title: value.title, creator: value.creator, category: category)
                        .map(RadarPlaylistArtworkStore.cardArtwork(for:))
                let isOwnPlaylist = value.creatorID == owner
                let isChart = !isOwnPlaylist && (account.home?.isChartPlaylist(id: value.id, playlist: value) == true || value.isOfficialChart)
                let resolvedCoverURL = isChart
                    ? (music.loadedPlaylistCover(id: value.id) ?? account.home?.chartFirstSongArtworkURL(id: value.id))
                    : value.artworkURL
                let cover = radarCover ?? artwork(resolvedCoverURL, music: music, placeholder: .playlist, cachedCovers: cachedCovers)
                let title = isOwnPlaylist ? value.title : NeteasePlaylistTitle.display(value.title, creator: value.creator, category: category)
                let creatorSubtitle = isOwnPlaylist ? value.creator : NeteaseBrandText.display(value.creator)
                var item = LibraryPlaylistItem(id: PlaylistRouteIdentity.accountID(owner: owner, playlistID: value.id), title: title,
                    artwork: cover, addedOrder: music.playlists.count - index,
                    sourceOwnerID: ownerID, subtitle: creatorSubtitle)
                item.addedAt = value.createTime
                item.updatedAt = value.updateTime
                item.isSubscribed = value.isSubscribed == true
                item.isAccountEditable = value.isManageable(by: owner)
                item.description = isOwnPlaylist ? (value.description ?? "") : NeteaseBrandText.display(value.description ?? "")
                item.accountPrivacyIsKnown = value.privacy == 10 || value.privacy == 0
                item.showsOnProfile = value.privacy == 0
                return item
            }
            var contents: [String: [LibrarySongItem]] = [:]
            contents.reserveCapacity(music.playlistTracks.count)
            for (id, tracks) in music.playlistTracks {
                contents[PlaylistRouteIdentity.accountID(owner: owner, playlistID: id)] = tracks.map {
                    let stableID = OnlineSongIdentity.format(owner: owner, song: $0)
                    return byID[stableID] ?? .unavailable(stableID)
                }
            }
            container.playlistLibrary.replaceOnlinePlaylists(items: playlists, songs: contents, ownerID: ownerID)
            if songsChanged || ownerChanged {
                container.playlistLibrary.reconcileOnlineSongs(container.allSongs, excludingReadOnly: true)
                container.player.reconcileAvailability(songForID: container.runtime.visibleSong(id:))
            }
        }
        let localFavoritesCount = container.songLibrary.localSongs.filter {
            $0.isFavorite && container.favoriteSourceSongID(for: $0.id) == nil
        }.count
        for item in container.playlistLibrary.playlists where item.sourceOwnerID == ownerID || item.id == "favorites" {
            guard let id = Self.playlistID(item.id, music: music) else {
                container.playlistLibrary.setOnlineHasMore(item.id, false)
                continue
            }
            container.playlistLibrary.setPlaylistDetailReceived(music.hasReceivedPlaylistPage(id: id), for: item.id)
            let localCount = item.id == "favorites" ? localFavoritesCount : (container.playlistLibrary.onlinePreferences[item.id]?.localTracks?.count ?? 0)
            container.playlistLibrary.setOnlineHasMore(item.id, music.hasMorePlaylist(id: id) && !(item.isAccountEditable && music.isOffline), totalCount: music.playlistTotalCount(id: id) + localCount)
            container.playlistLibrary.updateOnlineSongs(playlistID: item.id, songs: container.playlistLibrary.contents[item.id] ?? [],
                error: music.playlistErrors[id], loading: music.loadingPlaylists.contains(id))
        }
    }

    nonisolated private static func isFavoriteOnlyChange(from old: Content, to new: Content) -> Bool {
        guard old.liked != new.liked || old.likedAt != new.likedAt else { return false }
        guard old.owner == new.owner, old.revision == new.revision, old.songs == new.songs,
              old.playlists.filter({ !$0.isFavorites }) == new.playlists.filter({ !$0.isFavorites }) else { return false }
        let favorites = Set((old.playlists + new.playlists).filter(\.isFavorites).map(\.id))
        return old.tracks.filter { !favorites.contains($0.key) } == new.tracks.filter { !favorites.contains($0.key) }
    }

    private func projectedSong(_ value: NeteaseMusicSong, owner: Int64, music: NeteaseMusicStore,
                               cachedCovers: [URL: URL]? = nil) -> LibrarySongItem {
        let favorite = account.songFavorite(value.id, owner: owner) ?? .unliked
        let cachedCover = value.artworkURL.flatMap { cachedCovers?[$0] ?? music.cachedArtworkURL($0) }
        return projectionCache.project(
            value,
            owner: String(owner),
            revision: music.sessionRevision,
            isFavorite: favorite.isFavorite,
            favoriteAddedAt: favorite.addedAt,
            cachedArtworkURL: cachedCover
        ) {
            song(value, owner: owner, music: music, cachedCovers: cachedCovers)
        }
    }

    private func song(_ value: NeteaseMusicSong, owner: Int64, music: NeteaseMusicStore,
                      cachedCovers: [URL: URL]? = nil) -> LibrarySongItem {
        let item = makeSong(value, owner: owner, music: music, cachedCovers: cachedCovers)
        return item.retainingArtwork(from: container.songLibrary.song(id: item.id))
    }

    func makeSong(_ value: NeteaseMusicSong, owner: Int64, music: NeteaseMusicStore,
                  cachedCovers: [URL: URL]? = nil) -> LibrarySongItem {
        let artworkURL = value.artworkURL.flatMap { cachedCovers?[$0] ?? music.cachedArtworkURL($0) }
        return OnlineSongProjector.makeSong(
            value,
            id: OnlineSongIdentity.format(owner: owner, song: value.id),
            artwork: artwork(value.artworkURL, music: music, placeholder: .missing, cachedCovers: cachedCovers),
            artworkURL: artworkURL,
            favorite: account.songFavorite(value.id, owner: owner) ?? .unliked
        )
    }

    private func recordKnownArtworkFile(remote: URL, file: URL) {
        let standardized = file.standardizedFileURL
        knownRemoteToFile[remote] = standardized
        knownFileToRemote[standardized] = remote
    }

    private func isSameOwnerMusicArtworkKey(_ id: String, music: NeteaseMusicStore, owner: Int64) -> Bool {
        guard let key = DeferredArtworkKey(rawValue: id), key.domain == .music else { return false }
        if key.session == music.sessionRevision.uuidString { return true }
        if knownSessionRevisions.contains(key.session) { return true }
        let ownerID = String(owner)
        return container.player.occurrences.contains {
            ($0.song.onlineOwnerID == ownerID || $0.song.onlineOwnerID == nil) && $0.song.artwork.loadID == id
        }
    }

    private func artwork(_ remote: URL?, music: NeteaseMusicStore, placeholder: ArtworkPlaceholder,
                         cachedCovers: [URL: URL]? = nil) -> Artwork {
        guard let remote else { return placeholder == .playlist ? .playlist : .missing }
        knownSessionRevisions.insert(music.sessionRevision.uuidString)
        if let file = cachedCovers?[remote] ?? music.cachedArtworkURL(remote) {
            recordKnownArtworkFile(remote: remote, file: file)
            return .file(file)
        }
        return .deferred(id: DeferredArtworkKey(domain: .music, session: music.sessionRevision, url: remote).rawValue, placeholder: placeholder)
    }

    func requestArtwork(for id: String) {
        guard let music = account.music, let owner = music.userID, owner == account.profile?.userID else { return }
        let allowStale = isSameOwnerMusicArtworkKey(id, music: music, owner: owner)
        guard let url = DeferredArtworkRoute.remote(id, session: music.sessionRevision, domain: .music, allowStaleSession: allowStale) else { return }
        music.requestArtwork([url])
    }

    func resolvePlaylistArtworkFile(for id: String, cachedOnly: Bool) async -> URL? {
        guard let music = account.music, let owner = music.userID, let home = account.home else { return nil }
        let revision = music.sessionRevision
        let isCurrent = { self.account.sessionOwnerID == owner && music.sessionRevision == revision }
        return await DeferredArtworkRoute.cachedFile(id, session: revision, domain: .libraryPlaylist,
            isCurrent: isCurrent) { key in
                guard let number = key.playlistID else { return nil }
                if let file = await music.cachedPlaylistCoverFile(id: number) { return file }
                guard isCurrent() else { return nil }
                if cachedOnly { return await home.cachedPlaylistCoverFile(id: number, owner: owner) }
                if home.userID != owner { await account.restoreHomeCachedContent() }
                guard isCurrent(), home.userID == owner else { return nil }
                return try? await home.playlistArtworkFile(id: number)
            }
    }

    func cachedArtworkFile(for id: String) async -> URL? {
        await resolveArtworkFile(for: id, cachedOnly: true)
    }

    func resolveArtworkFile(for id: String, cachedOnly: Bool = false) async -> URL? {
        guard let music = account.music, let owner = music.userID else { return nil }
        let revision = music.sessionRevision
        let allowStale = isSameOwnerMusicArtworkKey(id, music: music, owner: owner)
        return await DeferredArtworkRoute.cachedFile(id, session: revision, domain: .music,
            allowStaleSession: allowStale,
            isCurrent: { revision == music.sessionRevision && music.userID == owner && account.profile?.userID == owner }) { key in
                guard let url = key.remoteURL else { return nil }
                return await music.resolveArtworkFile(url, cachedOnly: cachedOnly)
            }
    }

    @discardableResult
    func handleMissingQueueArtworkFile(_ url: URL) -> Bool {
        guard let music = account.music, let owner = music.userID, owner == account.profile?.userID else { return false }
        let ownerID = String(owner)
        let standardized = url.standardizedFileURL
        var replacements: [String: LibrarySongItem] = [:]
        var remotesToRequest: [URL] = []
        for entry in container.player.occurrences {
            let queued = entry.song
            guard queued.onlineOwnerID == ownerID || queued.onlineOwnerID == nil else { continue }
            let fileURL: URL?
            if let existing = queued.artworkURL { fileURL = existing }
            else if case .file(let existing) = queued.artwork { fileURL = existing }
            else { fileURL = nil }
            guard fileURL?.standardizedFileURL == standardized else { continue }
            let remote = knownFileToRemote[standardized]
                ?? queued.onlineSongID.flatMap { artworkIndex[$0]?.artworkURL ?? music.songs[$0]?.artworkURL }
            guard let remote else { continue }
            var updated = queued
            updated.artwork = .deferred(id: DeferredArtworkKey(domain: .music, session: music.sessionRevision, url: remote).rawValue, placeholder: .missing)
            updated.artworkURL = nil
            replacements[queued.id] = updated
            remotesToRequest.append(remote)
        }
        guard !replacements.isEmpty else { return false }
        if let remote = knownFileToRemote.removeValue(forKey: standardized) {
            knownRemoteToFile.removeValue(forKey: remote)
        }
        container.player.updateArtwork(replacements)
        music.requestArtwork(remotesToRequest)
        return true
    }

    private func scheduleArtworkPublish(_ urls: Set<URL>) {
        guard let music = account.music else { return }
        let session = music.sessionRevision
        artworkBatcher.enqueue(urls, session: session,
            isCurrent: { [weak self] in self?.account.music === music && music.sessionRevision == session },
            publish: { [weak self] in self?.publishArtwork($0) })
    }

    private func publishArtwork(_ urls: Set<URL>) {
        guard container.runtime.isInitialLibraryReady, let music = account.music, let owner = music.userID,
              owner == account.profile?.userID else { return }
        let ownerID = String(owner)
        knownSessionRevisions.insert(music.sessionRevision.uuidString)
        var songs: [String: LibrarySongItem] = [:]
        if published?.owner == owner {
            for value in artworkIndex.values(matching: urls) {
                let updated = makeSong(value, owner: owner, music: music)
                songs[updated.id] = updated
                if let previous = projectionCache[value.id] {
                    projectionCache[value.id] = OnlineSongProjectionCache.Entry(
                        owner: ownerID,
                        revision: music.sessionRevision,
                        source: value,
                        isFavorite: previous.isFavorite,
                        favoriteAddedAt: previous.favoriteAddedAt,
                        cachedArtworkURL: updated.artworkURL,
                        item: updated
                    )
                }
            }
        }
        for entry in container.player.occurrences {
            let queued = entry.song
            guard songs[queued.id] == nil,
                  queued.onlineOwnerID == ownerID || queued.onlineOwnerID == nil else { continue }
            if let loadID = queued.artwork.loadID,
               let key = DeferredArtworkKey(rawValue: loadID),
               key.domain == .music,
               let remote = key.remoteURL,
               urls.contains(remote),
               let file = music.cachedArtworkURL(remote) {
                var replacement = queued
                replacement.artwork = .file(file)
                replacement.artworkURL = file
                songs[queued.id] = replacement
                recordKnownArtworkFile(remote: remote, file: file)
            } else if let songID = queued.onlineSongID,
                      let source = artworkIndex[songID] ?? music.songs[songID],
                      let remote = source.artworkURL,
                      urls.contains(remote) {
                songs[queued.id] = makeSong(source, owner: owner, music: music)
            } else {
                let fileURL: URL?
                if let existing = queued.artworkURL { fileURL = existing }
                else if case .file(let existing) = queued.artwork { fileURL = existing }
                else { fileURL = nil }
                if let fileURL, fileURL.isFileURL {
                    let standardized = fileURL.standardizedFileURL
                    if let remote = urls.first(where: { knownRemoteToFile[$0] == standardized }),
                       music.cachedArtworkURL(remote) == nil {
                        var replacement = queued
                        replacement.artwork = artwork(remote, music: music, placeholder: .missing)
                        replacement.artworkURL = nil
                        songs[queued.id] = replacement
                    }
                }
            }
        }
        for remote in urls {
            if let file = music.cachedArtworkURL(remote) {
                recordKnownArtworkFile(remote: remote, file: file)
            } else if let evictedFile = knownRemoteToFile.removeValue(forKey: remote) {
                knownFileToRemote.removeValue(forKey: evictedFile)
            }
        }
        var covers: [String: Artwork] = [:]
        if published?.owner == owner {
            for item in music.playlists {
                let isOwnPlaylist = item.creatorID == owner
                let isRadar = !isOwnPlaylist &&
                    RadarPlaylistTheme.match(title: item.title, creator: item.creator, category: account.home?.officialPlaylistCategory(id: item.id)) != nil
                guard !isRadar else { continue }
                let isChart = !isOwnPlaylist && (account.home?.isChartPlaylist(id: item.id, playlist: item) == true || item.isOfficialChart)
                let remote = isChart
                    ? (music.loadedPlaylistCover(id: item.id) ?? account.home?.chartFirstSongArtworkURL(id: item.id))
                    : item.artworkURL
                if let remote, urls.contains(remote) {
                    covers[PlaylistRouteIdentity.accountID(owner: owner, playlistID: item.id)] = artwork(remote, music: music, placeholder: .playlist)
                }
            }
        }
        container.player.updateArtwork(songs)
        container.songLibrary.updateOnlineArtwork(songs)
        container.playlistLibrary.updateArtwork(songs: songs, playlists: covers)
    }
}

extension NeteaseAccountError: PlaybackErrorClassifying {
    var actionablePlaybackMessage: String? {
        switch self {
        case .authenticationRequired: "请登录网易云音乐。"
        case .invalidSavedSession: "请重新登录网易云音乐。"
        default: nil
        }
    }
}

extension NeteaseMusicError: PlaybackErrorClassifying {
    var actionablePlaybackMessage: String? {
        switch self {
        case .unavailable: "此歌曲当前没有可用的完整音源。"
        }
    }
}
