import CryptoKit
import Foundation
import FrontAMCore
import Intents
import Observation

enum MediaSuggestionSubscriptionStatus: Equatable, Sendable {
    case unknown
    case subscribed
}

struct MediaSuggestionRenderedItem: Equatable, Sendable {
    let id: MediaSuggestionContainerID
    let title: String
    let subtitle: String?
    let artworkJPEGData: Data?
}

@MainActor
protocol MediaSuggestionSystemSubmitting: AnyObject {
    func applyUserContext(libraryItemCount: Int?, subscriptionStatus: MediaSuggestionSubscriptionStatus)
    func donatePlayIntent(_ item: MediaSuggestionRenderedItem, groupID: String) async
    func setSuggestedIntents(_ items: [MediaSuggestionRenderedItem])
    func deleteDonations(identifiers: [String]) async
    func deleteDonations(groupID: String) async
}

@MainActor
final class SystemMediaSuggestionSubmitter: MediaSuggestionSystemSubmitting {
    func applyUserContext(libraryItemCount: Int?, subscriptionStatus: MediaSuggestionSubscriptionStatus) {
        let context = INMediaUserContext()
        context.numberOfLibraryItems = libraryItemCount
        switch subscriptionStatus {
        case .subscribed:
            context.subscriptionStatus = .subscribed
        case .unknown:
            context.subscriptionStatus = .unknown
        }
        context.becomeCurrent()
    }

    func donatePlayIntent(_ item: MediaSuggestionRenderedItem, groupID: String) async {
        let intent = Self.makePlayMediaIntent(for: item)
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.identifier = item.id.rawValue
        interaction.groupIdentifier = groupID
        await withCheckedContinuation { continuation in
            interaction.donate { _ in
                continuation.resume()
            }
        }
    }

    func setSuggestedIntents(_ items: [MediaSuggestionRenderedItem]) {
        let intents = items.map(Self.makePlayMediaIntent(for:))
        INUpcomingMediaManager.shared.setSuggestedMediaIntents(NSOrderedSet(array: intents))
    }

    func deleteDonations(identifiers: [String]) async {
        guard !identifiers.isEmpty else { return }
        await withCheckedContinuation { continuation in
            INInteraction.delete(with: identifiers) { _ in
                continuation.resume()
            }
        }
    }

    func deleteDonations(groupID: String) async {
        await withCheckedContinuation { continuation in
            INInteraction.delete(with: groupID) { _ in
                continuation.resume()
            }
        }
    }

    private static func makePlayMediaIntent(for item: MediaSuggestionRenderedItem) -> INPlayMediaIntent {
        let artwork = item.artworkJPEGData.map { INImage(imageData: $0) }
        let mediaItem = INMediaItem(
            identifier: item.id.rawValue,
            title: item.title,
            type: item.id.isAlbum ? .album : .playlist,
            artwork: artwork,
            artist: item.subtitle
        )
        let intent = INPlayMediaIntent(
            mediaItems: nil,
            mediaContainer: mediaItem,
            playShuffled: nil,
            playbackRepeatMode: .unknown,
            resumePlayback: nil,
            playbackQueueLocation: .unknown,
            playbackSpeed: nil,
            mediaSearch: nil
        )
        if let artwork {
            intent.setImage(artwork, forParameterNamed: \.mediaContainer)
        }
        return intent
    }
}

@MainActor
final class MediaSuggestionsCoordinator {
    static let shared = MediaSuggestionsCoordinator()

    private struct SuggestionFingerprint: Equatable {
        struct Entry: Equatable {
            let id: MediaSuggestionContainerID
            let title: String
            let subtitle: String?
            let artworkDigest: String?
        }

        let entries: [Entry]

        init(_ items: [MediaSuggestionRenderedItem]) {
            entries = items.map { item in
                let digest = item.artworkJPEGData.map { SHA256.hexDigest(of: $0) }
                return Entry(id: item.id, title: item.title, subtitle: item.subtitle, artworkDigest: digest)
            }
        }
    }

    private weak var runtime: AppRuntime?
    private let submitter: any MediaSuggestionSystemSubmitting
    private let debounceDuration: Duration
    private var debounceTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var lastSubmittedFingerprint: SuggestionFingerprint?
    private var lastDonatedContainerID: MediaSuggestionContainerID?
    private var observedAccountOwnerID: String?
    private var observedIsOffline: Bool?
    private var forceNextSubmit = false

    init(
        submitter: (any MediaSuggestionSystemSubmitting)? = nil,
        debounceDuration: Duration = .milliseconds(350)
    ) {
        self.submitter = submitter ?? SystemMediaSuggestionSubmitter()
        self.debounceDuration = debounceDuration
    }

    func attach(runtime: AppRuntime) {
        guard self.runtime !== runtime else { return }
        self.runtime = runtime
        observedAccountOwnerID = runtime.resolvedPlaybackAccountID
        observedIsOffline = runtime.account.music?.isOffline == true
        observeAccountAndNetwork()
    }

    func handleInitialRestoreCompleted() {
        updateUserContext()
        scheduleRefresh(immediate: true)
    }

    func updateUserContext() {
        guard let runtime else { return }
        let songCount = runtime.container.allSongs.count
        let albumCount = runtime.container.albums.count
        let playlistCount = runtime.container.playlistLibrary.playlists.count
        let total = songCount + albumCount + playlistCount
        let status: MediaSuggestionSubscriptionStatus = runtime.resolvedPlaybackAccountID != nil ? .subscribed : .unknown
        guard total > 0 || status == .subscribed else { return }
        submitter.applyUserContext(libraryItemCount: total > 0 ? total : nil, subscriptionStatus: status)
    }

    func recordCollectionPlaybackStarted(_ reference: PlaybackCollectionReference) {
        guard let containerID = MediaSuggestionContainerID(reference: reference) else { return }
        guard containerID != lastDonatedContainerID else { return }
        lastDonatedContainerID = containerID

        guard let runtime else { return }
        let snapshot = makeDonationCandidate(for: containerID, reference: reference, runtime: runtime)
        Task { @MainActor [weak self, weak runtime] in
            guard let self, let runtime else { return }
            let artworkData = await MediaSuggestionArtworkResolver.resolveJPEGData(
                primary: snapshot.artworkInput,
                fallback: snapshot.fallbackArtworkInput,
                runtime: runtime,
                onDeferredArtworkReady: { [weak self] in self?.scheduleRefresh(immediate: false) }
            )
            let item = MediaSuggestionRenderedItem(
                id: containerID,
                title: snapshot.title,
                subtitle: snapshot.subtitle,
                artworkJPEGData: artworkData
            )
            await self.submitter.donatePlayIntent(item, groupID: containerID.ownerScopeGroupID)
            self.scheduleRefresh(immediate: false)
        }
    }

    func handleQueueCleared() {
        lastDonatedContainerID = nil
    }

    func handleContainerDeleted(_ containerID: MediaSuggestionContainerID) {
        if lastDonatedContainerID == containerID {
            lastDonatedContainerID = nil
        }
        forceNextSubmit = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.submitter.deleteDonations(identifiers: [containerID.rawValue])
            self.scheduleRefresh(immediate: true)
        }
    }

    func handleAccountLoggedOut(previousOwnerID: String?) {
        if let previousOwnerID, lastDonatedContainerID?.requiredOwnerID == previousOwnerID {
            lastDonatedContainerID = nil
        }
        forceNextSubmit = true
        updateUserContext()
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let previousOwnerID, !previousOwnerID.isEmpty {
                await self.submitter.deleteDonations(groupID: "account:\(previousOwnerID)")
            }
            self.scheduleRefresh(immediate: true)
        }
    }

    func scheduleRefresh(immediate: Bool = false) {
        guard runtime != nil else { return }
        debounceTask?.cancel()
        if immediate {
            debounceTask = nil
            startPublishTask()
            return
        }
        let delay = debounceDuration
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.startPublishTask()
        }
    }

    func waitForPendingPublish() async {
        if let debounceTask { await debounceTask.value }
        if let publishTask { await publishTask.value }
    }

    private func observeAccountAndNetwork() {
        guard let runtime else { return }
        let account = runtime.account
        withObservationTracking {
            _ = account.profile?.userID
            _ = account.hasRestored
            _ = account.isLoggingOut
            _ = account.validationState
            _ = account.music?.userID
            _ = account.music?.isOffline
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAccountAndNetwork() }
        }

        let nextOwner = runtime.resolvedPlaybackAccountID
        let nextOffline = account.music?.isOffline == true
        let previousOwner = observedAccountOwnerID
        let ownerChanged = previousOwner != nextOwner
        let offlineChanged = observedIsOffline != nextOffline
        observedAccountOwnerID = nextOwner
        observedIsOffline = nextOffline

        if let previousOwner, ownerChanged {
            handleAccountLoggedOut(previousOwnerID: previousOwner)
        } else if ownerChanged {
            updateUserContext()
            scheduleRefresh(immediate: false)
        } else if offlineChanged {
            forceNextSubmit = true
            scheduleRefresh(immediate: false)
        }
    }

    private func startPublishTask() {
        publishTask?.cancel()
        generation &+= 1
        let expectedGeneration = generation
        let forced = forceNextSubmit
        forceNextSubmit = false
        publishTask = Task { @MainActor [weak self] in
            await self?.publishSuggestions(expectedGeneration: expectedGeneration, forceSubmit: forced)
        }
    }

    private func publishSuggestions(expectedGeneration: UInt64, forceSubmit: Bool) async {
        guard let runtime else { return }
        let activeOwner = runtime.resolvedPlaybackAccountID
        let isOffline = runtime.account.music?.isOffline == true
        let rawCandidates = collectCandidates(runtime: runtime, activeOwner: activeOwner, isOffline: isOffline)
        let ranked = MediaSuggestionCandidateRanker.rank(
            candidates: rawCandidates,
            activeOwnerID: activeOwner,
            isOffline: isOffline
        )

        var rendered: [MediaSuggestionRenderedItem] = []
        rendered.reserveCapacity(ranked.count)
        for candidate in ranked {
            guard !Task.isCancelled, generation == expectedGeneration else { return }
            let artworkData = await MediaSuggestionArtworkResolver.resolveJPEGData(
                primary: candidate.artworkInput,
                fallback: candidate.fallbackArtworkInput,
                runtime: runtime,
                onDeferredArtworkReady: { [weak self] in self?.scheduleRefresh(immediate: false) }
            )
            rendered.append(
                MediaSuggestionRenderedItem(
                    id: candidate.id,
                    title: candidate.title,
                    subtitle: candidate.subtitle,
                    artworkJPEGData: artworkData
                )
            )
        }

        guard !Task.isCancelled, generation == expectedGeneration else { return }
        let fingerprint = SuggestionFingerprint(rendered)
        if !forceSubmit, fingerprint == lastSubmittedFingerprint { return }
        lastSubmittedFingerprint = fingerprint
        submitter.setSuggestedIntents(rendered)
    }

    private func collectCandidates(
        runtime: AppRuntime,
        activeOwner: String?,
        isOffline: Bool
    ) -> [MediaSuggestionCandidate] {
        let container = runtime.container
        let player = container.player
        let playlistLibrary = container.playlistLibrary
        let deletedAlbumIDs = container.deletedAlbums.ids
        var candidates: [MediaSuggestionCandidate] = []

        // 0. Active collection (so user can resume effortlessly from Control Center)
        if let activeRef = player.activeCollection,
           let activeID = MediaSuggestionContainerID(reference: activeRef) {
            let item = makeDonationCandidate(for: activeID, reference: activeRef, runtime: runtime)
            let isOfflineOK = isContainerOfflinePlayable(activeID, runtime: runtime)
            candidates.append(
                MediaSuggestionCandidate(
                    id: activeID,
                    title: item.title,
                    subtitle: item.subtitle,
                    artworkInput: item.artworkInput,
                    fallbackArtworkInput: item.fallbackArtworkInput,
                    tier: .active,
                    orderKey: 1,
                    isOnline: activeID.requiresOnlineReadiness,
                    isOfflinePlayable: isOfflineOK
                )
            )
        }

        // 1. Recently played playlists
        for playlist in playlistLibrary.playlists where playlist.lastPlayedAt != nil {
            guard let candidate = makePlaylistCandidate(
                playlist,
                tier: .recentPlayed,
                orderKey: playlist.lastPlayedAt?.timeIntervalSince1970 ?? Double(playlist.lastPlayedOrder),
                runtime: runtime,
                activeOwner: activeOwner
            ) else { continue }
            candidates.append(candidate)
        }

        // 1b. Recently played albums inferred from player history
        let recentSongs = player.recentlyPlayedSongs
        for (index, song) in recentSongs.prefix(24).enumerated() {
            let recency = Double(24 - index)
            if let onlineAlbumID = song.onlineAlbumID, onlineAlbumID > 0 {
                let routeID = CatalogRouteIdentity.albumID(onlineAlbumID)
                guard !deletedAlbumIDs.contains(routeID) else { continue }
                let id = MediaSuggestionContainerID.onlineAlbum(ownerID: activeOwner, albumID: onlineAlbumID)
                let offlineOK = container.downloadedAlbumDetail(routeID) != nil || player.canPlayOffline(song)
                let title = song.album.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                candidates.append(
                    MediaSuggestionCandidate(
                        id: id,
                        title: title,
                        subtitle: song.albumArtist,
                        artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: song.artwork),
                        fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: [song]),
                        tier: .recentPlayed,
                        orderKey: recency,
                        isOnline: true,
                        isOfflinePlayable: offlineOK
                    )
                )
            } else if !song.isOnline, !deletedAlbumIDs.contains(song.albumID),
                      let detail = container.albumDetail(song.albumID), !detail.songs.isEmpty {
                let id = MediaSuggestionContainerID.localAlbum(albumID: song.albumID)
                candidates.append(
                    MediaSuggestionCandidate(
                        id: id,
                        title: detail.title,
                        subtitle: detail.subtitle,
                        artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: detail.artwork),
                        fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: detail.songs),
                        tier: .recentPlayed,
                        orderKey: recency,
                        isOnline: false,
                        isOfflinePlayable: true
                    )
                )
            }
        }

        // 2. Daily Recommended + Favorites
        if let activeOwner {
            let dailySongs = runtime.home.cachedDailySongsForWidget
            if !dailySongs.isEmpty {
                let offlineDaily = dailySongs.contains { player.canPlayOffline($0) }
                candidates.append(
                    MediaSuggestionCandidate(
                        id: .dailyRecommended(ownerID: activeOwner),
                        title: "每日推荐",
                        subtitle: "今日推荐歌单",
                        artworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: dailySongs),
                        tier: .dailyOrFavorites,
                        orderKey: 2,
                        isOnline: true,
                        isOfflinePlayable: offlineDaily
                    )
                )
            }
        }

        let favorites = container.favorites
        if !favorites.isEmpty {
            let favOffline = favorites.contains { player.canPlayOffline($0) }
            let favArtwork = playlistLibrary.playlist("favorites")?.artwork ?? .favorites
            candidates.append(
                MediaSuggestionCandidate(
                    id: .favorites(ownerID: activeOwner),
                    title: "喜爱歌曲",
                    subtitle: nil,
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                        from: favArtwork,
                        playlistID: "favorites",
                        playlistLibrary: playlistLibrary
                    ),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: favorites),
                    tier: .dailyOrFavorites,
                    orderKey: 1,
                    isOnline: activeOwner != nil && !favorites.contains(where: { !$0.isOnline }),
                    isOfflinePlayable: favOffline
                )
            )
        }

        // 3. Pinned albums & playlists
        for (index, item) in container.pinned.enumerated() {
            guard let route = item.route else { continue }
            guard let candidate = makeShelfItemCandidate(
                item,
                route: route,
                tier: .pinned,
                orderKey: Double(container.pinned.count - index),
                runtime: runtime,
                activeOwner: activeOwner,
                deletedAlbumIDs: deletedAlbumIDs
            ) else { continue }
            candidates.append(candidate)
        }

        // 4. Recently added + Home radar / featured cards
        for (index, item) in container.recentlyAdded.enumerated() {
            guard let route = item.route else { continue }
            guard let candidate = makeShelfItemCandidate(
                item,
                route: route,
                tier: .recentOrHome,
                orderKey: Double(100 - index),
                runtime: runtime,
                activeOwner: activeOwner,
                deletedAlbumIDs: deletedAlbumIDs
            ) else { continue }
            candidates.append(candidate)
        }

        if let activeOwner, !isOffline {
            for (index, heroItem) in runtime.home.heroDeckModel.items.enumerated() {
                switch heroItem {
                case .radarPlaylist(let radar):
                    let id = MediaSuggestionContainerID.homePlaylist(ownerID: activeOwner, playlistID: radar.playlistID)
                    let artworkID = RadarPlaylistArtworkStore.deferredArtworkID(for: radar.theme)
                    candidates.append(
                        MediaSuggestionCandidate(
                            id: id,
                            title: radar.title,
                            subtitle: radar.artistNames.prefix(2).joined(separator: "、"),
                            artworkInput: .deferred(artworkID),
                            tier: .recentOrHome,
                            orderKey: Double(50 - index),
                            isOnline: true,
                            isOfflinePlayable: false
                        )
                    )
                case .coverCard(let card):
                    guard case .navigate(let route) = card.action else { continue }
                    if case .playlist(let routeID) = route,
                       let number = PlaylistRouteIdentity(routeID).onlinePlaylistNumber {
                        candidates.append(
                            MediaSuggestionCandidate(
                                id: .homePlaylist(ownerID: activeOwner, playlistID: number),
                                title: card.title,
                                subtitle: card.subtitle.isEmpty ? nil : card.subtitle,
                                artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: card.artwork),
                                tier: .recentOrHome,
                                orderKey: Double(40 - index),
                                isOnline: true,
                                isOfflinePlayable: false
                            )
                        )
                    } else if case .album(let routeID) = route,
                              let number = CatalogRouteIdentity.parseAlbumID(routeID) {
                        candidates.append(
                            MediaSuggestionCandidate(
                                id: .onlineAlbum(ownerID: activeOwner, albumID: number),
                                title: card.title,
                                subtitle: card.subtitle.isEmpty ? nil : card.subtitle,
                                artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: card.artwork),
                                tier: .recentOrHome,
                                orderKey: Double(40 - index),
                                isOnline: true,
                                isOfflinePlayable: false
                            )
                        )
                    }
                default:
                    break
                }
            }
        }

        return candidates
    }

    private func makePlaylistCandidate(
        _ playlist: LibraryPlaylistItem,
        tier: MediaSuggestionCandidate.Tier,
        orderKey: Double,
        runtime: AppRuntime,
        activeOwner: String?
    ) -> MediaSuggestionCandidate? {
        let container = runtime.container
        let playlistLibrary = container.playlistLibrary
        let player = container.player

        if playlist.isSystem {
            let favorites = container.favorites
            guard !favorites.isEmpty else { return nil }
            return MediaSuggestionCandidate(
                id: .favorites(ownerID: activeOwner),
                title: playlist.title,
                subtitle: nil,
                artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                    from: playlist.artwork,
                    playlistID: playlist.id,
                    playlistLibrary: playlistLibrary
                ),
                fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: favorites),
                tier: tier,
                orderKey: orderKey,
                isOnline: activeOwner != nil && !favorites.contains(where: { !$0.isOnline }),
                isOfflinePlayable: favorites.contains { player.canPlayOffline($0) }
            )
        }

        let songs = playlistLibrary.songs(in: playlist.id)
        let id: MediaSuggestionContainerID
        let isOnline: Bool
        switch PlaylistRouteIdentity(playlist.id) {
        case .account(let owner, let number):
            id = .accountPlaylist(ownerID: String(owner), playlistID: number)
            isOnline = true
        case .homePlaylist(let number):
            id = .homePlaylist(ownerID: playlist.sourceOwnerID ?? activeOwner, playlistID: number)
            isOnline = true
        case .downloaded(let number):
            if let owner = playlist.sourceOwnerID ?? activeOwner {
                id = .accountPlaylist(ownerID: owner, playlistID: number)
            } else {
                id = .homePlaylist(ownerID: nil, playlistID: number)
            }
            isOnline = true
        case .local, .daily, .styleDaily:
            guard !songs.isEmpty else { return nil }
            id = .localPlaylist(playlistID: playlist.id)
            isOnline = false
        default:
            guard !songs.isEmpty else { return nil }
            id = .localPlaylist(playlistID: playlist.id)
            isOnline = false
        }

        let hasPendingRemote = isOnline && (!playlistLibrary.loadedOnlinePlaylistIDs.contains(playlist.id) || playlistLibrary.onlineHasMore.contains(playlist.id))
        let isEmpty = songs.isEmpty && !hasPendingRemote
        let offlineOK = !isOnline
            || songs.contains { player.canPlayOffline($0) }
            || !container.downloadedPlaylistSongs(playlist.id).isEmpty

        return MediaSuggestionCandidate(
            id: id,
            title: playlist.title,
            subtitle: playlist.subtitle,
            artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                from: playlist.artwork,
                playlistID: playlist.id,
                playlistLibrary: playlistLibrary
            ),
            fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs),
            tier: tier,
            orderKey: orderKey,
            isOnline: isOnline,
            isOfflinePlayable: offlineOK,
            isEmpty: isEmpty
        )
    }

    private func makeShelfItemCandidate(
        _ item: LibraryShelfItem,
        route: LibraryRoute,
        tier: MediaSuggestionCandidate.Tier,
        orderKey: Double,
        runtime: AppRuntime,
        activeOwner: String?,
        deletedAlbumIDs: Set<String>
    ) -> MediaSuggestionCandidate? {
        let container = runtime.container
        switch route {
        case .playlist(let id), .downloadedPlaylist(let id):
            guard let playlist = container.playlistLibrary.playlist(id) else { return nil }
            return makePlaylistCandidate(playlist, tier: tier, orderKey: orderKey, runtime: runtime, activeOwner: activeOwner)
        case .album(let id), .downloadedAlbum(let id):
            guard !deletedAlbumIDs.contains(id) else { return nil }
            if let catalogID = CatalogRouteIdentity.parseAlbumID(id) {
                let offlineOK = container.downloadedAlbumDetail(id) != nil
                    || container.songs.contains { $0.onlineAlbumID == catalogID && container.player.canPlayOffline($0) }
                return MediaSuggestionCandidate(
                    id: .onlineAlbum(ownerID: item.sourceOwnerID ?? activeOwner, albumID: catalogID),
                    title: item.title,
                    subtitle: item.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: item.artwork),
                    tier: tier,
                    orderKey: orderKey,
                    isOnline: true,
                    isOfflinePlayable: offlineOK
                )
            }
            guard let detail = container.albumDetail(id), !detail.songs.isEmpty else { return nil }
            return MediaSuggestionCandidate(
                id: .localAlbum(albumID: id),
                title: detail.title,
                subtitle: detail.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: detail.artwork),
                fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: detail.songs),
                tier: tier,
                orderKey: orderKey,
                isOnline: false,
                isOfflinePlayable: true
            )
        default:
            return nil
        }
    }

    private struct DonationSnapshot {
        let title: String
        let subtitle: String?
        let artworkInput: MediaSuggestionArtworkInput
        let fallbackArtworkInput: MediaSuggestionArtworkInput
    }

    private func makeDonationCandidate(
        for id: MediaSuggestionContainerID,
        reference: PlaybackCollectionReference,
        runtime: AppRuntime
    ) -> DonationSnapshot {
        let container = runtime.container
        let playlistLibrary = container.playlistLibrary
        let currentFallback = container.player.hasCurrent
            ? MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: [container.player.current])
            : MediaSuggestionArtworkInput.none

        switch id {
        case .favorites:
            let favArtwork = playlistLibrary.playlist("favorites")?.artwork ?? .favorites
            let songs = container.favorites
            return DonationSnapshot(
                title: reference.title.isEmpty ? "喜爱歌曲" : reference.title,
                subtitle: nil,
                artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                    from: favArtwork,
                    playlistID: "favorites",
                    playlistLibrary: playlistLibrary
                ),
                fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs) != .none
                    ? MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs)
                    : currentFallback
            )
        case .localAlbum(let albumID):
            if let detail = container.albumDetail(albumID) {
                return DonationSnapshot(
                    title: detail.title,
                    subtitle: detail.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: detail.artwork),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: detail.songs)
                )
            }
            return DonationSnapshot(title: reference.title, subtitle: nil, artworkInput: currentFallback, fallbackArtworkInput: .none)
        case .localPlaylist(let playlistID):
            if let playlist = playlistLibrary.playlist(playlistID) {
                let songs = playlistLibrary.songs(in: playlistID)
                return DonationSnapshot(
                    title: playlist.title,
                    subtitle: playlist.subtitle,
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                        from: playlist.artwork,
                        playlistID: playlistID,
                        playlistLibrary: playlistLibrary
                    ),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs)
                )
            }
            return DonationSnapshot(title: reference.title, subtitle: nil, artworkInput: currentFallback, fallbackArtworkInput: .none)
        case .onlineAlbum(_, let albumID):
            let routeID = CatalogRouteIdentity.albumID(albumID)
            if let detail = runtime.artists.albumDetail(albumID) ?? container.downloadedAlbumDetail(routeID) {
                return DonationSnapshot(
                    title: detail.title,
                    subtitle: detail.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: detail.artwork),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: detail.songs)
                )
            }
            return DonationSnapshot(title: reference.title, subtitle: nil, artworkInput: currentFallback, fallbackArtworkInput: .none)
        case .accountPlaylist(let owner, let playlistID):
            let fullID = "netease-playlist:\(owner):\(playlistID)"
            if let playlist = playlistLibrary.playlist(fullID) {
                let songs = playlistLibrary.songs(in: fullID)
                return DonationSnapshot(
                    title: playlist.title,
                    subtitle: playlist.subtitle,
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(
                        from: playlist.artwork,
                        playlistID: fullID,
                        playlistLibrary: playlistLibrary
                    ),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs)
                )
            }
            return DonationSnapshot(title: reference.title, subtitle: nil, artworkInput: currentFallback, fallbackArtworkInput: .none)
        case .homePlaylist(_, let playlistID):
            let routeID = "home:playlist:\(playlistID)"
            if let playlist = runtime.home.detailLibrary.playlist(routeID) {
                let songs = runtime.home.detailLibrary.songs(in: routeID)
                return DonationSnapshot(
                    title: playlist.title,
                    subtitle: playlist.subtitle,
                    artworkInput: MediaSuggestionArtworkResolver.artworkInput(from: playlist.artwork),
                    fallbackArtworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: songs)
                )
            }
            return DonationSnapshot(title: reference.title, subtitle: nil, artworkInput: currentFallback, fallbackArtworkInput: .none)
        case .dailyRecommended:
            let dailySongs = runtime.home.cachedDailySongsForWidget
            return DonationSnapshot(
                title: "每日推荐",
                subtitle: "今日推荐歌单",
                artworkInput: MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: dailySongs) != .none
                    ? MediaSuggestionArtworkResolver.fallbackSongArtworkInput(from: dailySongs)
                    : currentFallback,
                fallbackArtworkInput: currentFallback
            )
        }
    }

    private func isContainerOfflinePlayable(_ id: MediaSuggestionContainerID, runtime: AppRuntime) -> Bool {
        let container = runtime.container
        let player = container.player
        switch id {
        case .localAlbum, .localPlaylist:
            return true
        case .favorites:
            return container.favorites.contains { player.canPlayOffline($0) }
        case .onlineAlbum(_, let albumID):
            let routeID = CatalogRouteIdentity.albumID(albumID)
            return container.downloadedAlbumDetail(routeID) != nil
                || container.songs.contains { $0.onlineAlbumID == albumID && player.canPlayOffline($0) }
        case .accountPlaylist(let owner, let playlistID):
            let fullID = "netease-playlist:\(owner):\(playlistID)"
            return container.playlistLibrary.songs(in: fullID).contains { player.canPlayOffline($0) }
                || !container.downloadedPlaylistSongs("downloaded:playlist:\(playlistID)").isEmpty
        case .homePlaylist(_, let playlistID):
            return !container.downloadedPlaylistSongs("downloaded:playlist:\(playlistID)").isEmpty
        case .dailyRecommended:
            return runtime.home.cachedDailySongsForWidget.contains { player.canPlayOffline($0) }
        }
    }
}
