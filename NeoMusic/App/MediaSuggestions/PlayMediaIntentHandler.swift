import Foundation
import Intents
import UIKit

@MainActor
final class PlayMediaIntentHandler: NSObject, INPlayMediaIntentHandling {
    private static let executionTimeout: Duration = .seconds(7.5)
    private static var lastHandledContainerID: MediaSuggestionContainerID?
    private static var lastHandledTimestamp: Date?

    private let runtimeProvider: @MainActor () -> AppRuntime

    init(runtimeProvider: @escaping @MainActor () -> AppRuntime = { AppRuntime.shared }) {
        self.runtimeProvider = runtimeProvider
        super.init()
    }

    nonisolated func handle(
        intent: INPlayMediaIntent,
        completion: @escaping @Sendable (INPlayMediaIntentResponse) -> Void
    ) {
        let identifier = intent.mediaContainer?.identifier
            ?? intent.mediaItems?.first?.identifier
        let shuffled = intent.playShuffled ?? false
        Task { @MainActor in
            let code = await self.executePlayRequest(
                rawIdentifier: identifier,
                shuffled: shuffled,
                deduplicateRecent: false
            )
            completion(INPlayMediaIntentResponse(code: code, userActivity: nil))
        }
    }

    func handleUserActivity(_ userActivity: NSUserActivity) {
        guard userActivity.activityType == "INPlayMediaIntent",
              let intent = userActivity.interaction?.intent as? INPlayMediaIntent else {
            return
        }
        let identifier = intent.mediaContainer?.identifier ?? intent.mediaItems?.first?.identifier
        let shuffled = intent.playShuffled ?? false
        Task { @MainActor in
            _ = await self.executePlayRequest(
                rawIdentifier: identifier,
                shuffled: shuffled,
                deduplicateRecent: true
            )
        }
    }

    func executePlayRequest(
        rawIdentifier: String?,
        shuffled: Bool = false,
        deduplicateRecent: Bool = false
    ) async -> INPlayMediaIntentResponseCode {
        guard let rawIdentifier, let containerID = MediaSuggestionContainerID(rawValue: rawIdentifier) else {
            return .failureUnknownMediaType
        }

        if deduplicateRecent,
           Self.lastHandledContainerID == containerID,
           let lastTime = Self.lastHandledTimestamp,
           Date().timeIntervalSince(lastTime) < 2.0 {
            return .success
        }
        Self.lastHandledContainerID = containerID
        Self.lastHandledTimestamp = Date()

        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NeoMusic.PlayMediaIntent") {
            Task { @MainActor in
                if backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTaskID)
                    backgroundTaskID = .invalid
                }
            }
        }
        defer {
            if backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTaskID)
                backgroundTaskID = .invalid
            }
        }

        let runtime = runtimeProvider()
        runtime.start()

        let workTask = Task<INPlayMediaIntentResponseCode, Never> { @MainActor in
            await self.performPlay(containerID: containerID, shuffled: shuffled, runtime: runtime)
        }
        let timeoutTask = Task {
            try? await Task.sleep(for: Self.executionTimeout)
            workTask.cancel()
        }
        let result = await workTask.value
        timeoutTask.cancel()
        return result
    }

    private func performPlay(
        containerID: MediaSuggestionContainerID,
        shuffled: Bool,
        runtime: AppRuntime
    ) async -> INPlayMediaIntentResponseCode {
        if containerID.requiresOnlineReadiness {
            await runtime.waitForOnlinePlaybackReadiness()
        } else {
            await runtime.waitForLocalPlaybackReadiness()
        }
        guard !Task.isCancelled else { return .failure }

        let container = runtime.container
        let player = container.player

        // If tapping the exact container that is currently loaded & paused, resume instead of restarting from track 1.
        if !shuffled,
           player.hasCurrent,
           let active = player.activeCollection,
           containerID.matches(reference: active) {
            if !player.isPlaying {
                player.togglePlayback()
            }
            return .success
        }

        let isOffline = runtime.account.music?.isOffline == true
        let activeOwner = runtime.resolvedPlaybackAccountID

        switch containerID {
        case .localAlbum(let albumID):
            guard !container.deletedAlbums.ids.contains(albumID),
                  let detail = container.albumDetail(albumID), !detail.songs.isEmpty else {
                return .failureNoUnplayedContent
            }
            let reference = PlaybackCollectionReference(kind: .localAlbum, id: albumID, ownerID: nil, title: detail.title)
            return player.playSuggestedCollection(detail.songs, from: detail.title, shuffled: shuffled, collection: reference)
                ? .success : .failureNoUnplayedContent

        case .localPlaylist(let playlistID):
            guard let playlist = container.playlistLibrary.playlist(playlistID) else {
                return .failureNoUnplayedContent
            }
            let songs = container.playlistLibrary.songs(in: playlistID)
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let reference = PlaybackCollectionReference(kind: .localPlaylist, id: playlistID, ownerID: nil, title: playlist.title)
            return player.playSuggestedCollection(songs, from: playlist.title, shuffled: shuffled, collection: reference)
                ? .success : .failureNoUnplayedContent

        case .favorites(let expectedOwner):
            if let expectedOwner, activeOwner != expectedOwner {
                let localFavorites = container.favorites.filter { !$0.isOnline }
                guard !localFavorites.isEmpty else { return .failureRequiringAppLaunch }
                let reference = PlaybackCollectionReference(kind: .favorites, id: "favorites", ownerID: nil, title: "喜爱歌曲")
                return player.playSuggestedCollection(localFavorites, from: "喜爱歌曲", shuffled: shuffled, collection: reference)
                    ? .success : .failureNoUnplayedContent
            }
            if activeOwner != nil, container.favorites.isEmpty, !isOffline {
                await runtime.account.music?.loadFavoritesPreview(force: false)
                await runtime.onlineLibrary.finishPendingPublication()
            }
            guard !Task.isCancelled else { return .failure }
            let songs = container.favorites
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let reference = PlaybackCollectionReference(kind: .favorites, id: "favorites", ownerID: activeOwner, title: "喜爱歌曲")
            return player.playSuggestedCollection(songs, from: "喜爱歌曲", shuffled: shuffled, collection: reference, sourceOwnerID: activeOwner)
                ? .success : .failureNoUnplayedContent

        case .accountPlaylist(let owner, let playlistID):
            let fullID = "netease-playlist:\(owner):\(playlistID)"
            let downloadedID = "downloaded:playlist:\(playlistID)"

            if activeOwner != owner {
                let offlineSongs = container.downloadedPlaylistSongs(downloadedID)
                guard !offlineSongs.isEmpty else { return .failureRequiringAppLaunch }
                let title = container.playlistLibrary.playlist(downloadedID)?.title ?? "播放列表"
                let reference = PlaybackCollectionReference(kind: .onlinePlaylist, id: downloadedID, ownerID: nil, title: title)
                return player.playSuggestedCollection(offlineSongs, from: title, shuffled: shuffled, collection: reference)
                    ? .success : .failureNoUnplayedContent
            }

            if isOffline {
                let existing = container.playlistLibrary.songs(in: fullID).filter { player.canPlayOffline($0) }
                let songs = existing.isEmpty ? container.downloadedPlaylistSongs(downloadedID) : existing
                guard !songs.isEmpty else { return .failureNoUnplayedContent }
                let title = container.playlistLibrary.playlist(fullID)?.title
                    ?? container.playlistLibrary.playlist(downloadedID)?.title ?? "播放列表"
                let reference = PlaybackCollectionReference(kind: .onlinePlaylist, id: fullID, ownerID: owner, title: title)
                return player.playSuggestedCollection(songs, from: title, shuffled: shuffled, collection: reference, sourceOwnerID: owner)
                    ? .success : .failureNoUnplayedContent
            }

            var songs = container.playlistLibrary.songs(in: fullID)
            if songs.isEmpty {
                // Load first page only for fast cold-start playback within intentsd timeout.
                await runtime.onlineLibrary.loadOnlinePlaylist(id: fullID)
                guard !Task.isCancelled else { return .failure }
                songs = container.playlistLibrary.songs(in: fullID)
            }
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let title = container.playlistLibrary.playlist(fullID)?.title ?? "播放列表"
            let reference = PlaybackCollectionReference(kind: .onlinePlaylist, id: fullID, ownerID: owner, title: title)
            let started = player.playSuggestedCollection(songs, from: title, shuffled: shuffled, collection: reference, sourceOwnerID: owner)
            if started, container.playlistLibrary.onlineHasMore.contains(fullID) {
                Task { @MainActor in
                    _ = await container.playlistLibrary.completeOnlinePlaylist(id: fullID)
                }
            }
            return started ? .success : .failureNoUnplayedContent

        case .homePlaylist(let expectedOwner, let playlistID):
            if let activeOwner {
                let accountID = "netease-playlist:\(activeOwner):\(playlistID)"
                if container.playlistLibrary.playlist(accountID) != nil {
                    return await performPlay(
                        containerID: .accountPlaylist(ownerID: activeOwner, playlistID: playlistID),
                        shuffled: shuffled,
                        runtime: runtime
                    )
                }
            }

            let downloadedID = "downloaded:playlist:\(playlistID)"
            if isOffline {
                let offlineSongs = container.downloadedPlaylistSongs(downloadedID)
                guard !offlineSongs.isEmpty else { return .failureNoUnplayedContent }
                let title = container.playlistLibrary.playlist(downloadedID)?.title ?? "播放列表"
                let reference = PlaybackCollectionReference(kind: .onlinePlaylist, id: downloadedID, ownerID: activeOwner, title: title)
                return player.playSuggestedCollection(offlineSongs, from: title, shuffled: shuffled, collection: reference, sourceOwnerID: activeOwner)
                    ? .success : .failureNoUnplayedContent
            }

            if let expectedOwner, activeOwner != expectedOwner {
                return .failureRequiringAppLaunch
            }
            guard activeOwner != nil else { return .failureRequiringAppLaunch }

            let routeID = "home:playlist:\(playlistID)"
            var songs = runtime.home.detailLibrary.songs(in: routeID)
            if songs.isEmpty {
                do {
                    // First page only so large playlists start immediately.
                    try await runtime.home.load(routeID, complete: false)
                } catch {
                    return Task.isCancelled ? .failure : .failureNoUnplayedContent
                }
                guard !Task.isCancelled else { return .failure }
                songs = runtime.home.detailLibrary.songs(in: routeID)
            }
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let title = runtime.home.detailLibrary.playlist(routeID)?.title ?? "推荐歌单"
            let reference = PlaybackCollectionReference(kind: .onlinePlaylist, id: routeID, ownerID: activeOwner, title: title)
            return player.playSuggestedCollection(songs, from: title, shuffled: shuffled, collection: reference, sourceOwnerID: activeOwner)
                ? .success : .failureNoUnplayedContent

        case .onlineAlbum(let expectedOwner, let albumID):
            let routeID = CatalogRouteIdentity.albumID(albumID)
            if isOffline {
                let detail = container.downloadedAlbumDetail(routeID) ?? runtime.artists.albumDetail(albumID)
                let songs = (detail?.songs ?? []).filter { player.canPlayOffline($0) }
                guard !songs.isEmpty else { return .failureNoUnplayedContent }
                let title = detail?.title ?? songs.first?.album ?? "专辑"
                let reference = PlaybackCollectionReference(kind: .onlineAlbum, id: routeID, ownerID: activeOwner, title: title)
                return player.playSuggestedCollection(songs, from: title, shuffled: shuffled, collection: reference, sourceOwnerID: activeOwner)
                    ? .success : .failureNoUnplayedContent
            }

            if let expectedOwner, activeOwner != expectedOwner {
                let downloaded = container.downloadedAlbumDetail(routeID)?.songs.filter { player.canPlayOffline($0) } ?? []
                guard !downloaded.isEmpty else { return .failureRequiringAppLaunch }
                let title = container.downloadedAlbumDetail(routeID)?.title ?? "专辑"
                let reference = PlaybackCollectionReference(kind: .onlineAlbum, id: routeID, ownerID: nil, title: title)
                return player.playSuggestedCollection(downloaded, from: title, shuffled: shuffled, collection: reference)
                    ? .success : .failureNoUnplayedContent
            }

            var songs = runtime.artists.albumDetail(albumID)?.songs ?? []
            var title = runtime.artists.albumDetail(albumID)?.title
            if songs.isEmpty, let load = container.catalog.loadAlbumSongs {
                do {
                    songs = try await load(routeID)
                } catch {
                    return Task.isCancelled ? .failure : .failureNoUnplayedContent
                }
                guard !Task.isCancelled else { return .failure }
                title = runtime.artists.albumDetail(albumID)?.title ?? songs.first?.album
            }
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let resolvedTitle = title ?? "专辑"
            let reference = PlaybackCollectionReference(kind: .onlineAlbum, id: routeID, ownerID: activeOwner, title: resolvedTitle)
            return player.playSuggestedCollection(songs, from: resolvedTitle, shuffled: shuffled, collection: reference, sourceOwnerID: activeOwner)
                ? .success : .failureNoUnplayedContent

        case .dailyRecommended(let owner):
            guard activeOwner == owner else { return .failureRequiringAppLaunch }
            if isOffline {
                let songs = runtime.home.cachedDailySongsForWidget.filter { player.canPlayOffline($0) }
                guard !songs.isEmpty else { return .failureNoUnplayedContent }
                let snapshotID = runtime.account.home?.currentDailySnapshotID ?? "daily"
                let reference = PlaybackCollectionReference(kind: .daily, id: snapshotID, ownerID: owner, title: "每日推荐")
                return player.playSuggestedCollection(songs, from: "每日推荐", shuffled: shuffled, collection: reference, sourceOwnerID: owner)
                    ? .success : .failureNoUnplayedContent
            }

            var songs = runtime.home.cachedDailySongsForWidget
            var snapshotID = runtime.account.home?.currentDailySnapshotID
            if songs.isEmpty, let homeStore = runtime.account.home {
                do {
                    let result = try await homeStore.performQuickAction(.dailySongs, currentSongID: nil)
                    guard !Task.isCancelled else { return .failure }
                    if case .daily(let snapshot) = result {
                        snapshotID = snapshot.id
                        songs = snapshot.songs.filter { !$0.unavailable }.map { runtime.home.mapSong($0) }
                    }
                } catch {
                    return Task.isCancelled ? .failure : .failureNoUnplayedContent
                }
            }
            guard !songs.isEmpty else { return .failureNoUnplayedContent }
            let reference = PlaybackCollectionReference(kind: .daily, id: snapshotID ?? "daily", ownerID: owner, title: "每日推荐")
            return player.playSuggestedCollection(songs, from: "每日推荐", shuffled: shuffled, collection: reference, sourceOwnerID: owner)
                ? .success : .failureNoUnplayedContent
        }
    }
}
