import Foundation
import MediaPlayer

@MainActor
protocol PlaybackFavoriteServing {
    var supportsFavoriteToggle: Bool { get }
    func resolveFavoriteState(for song: LibrarySongItem) -> Bool?
    func toggleFavorite(for song: LibrarySongItem)
    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool
}

extension NowPlayingModel {
    var nowPlayingTarget: (song: LibrarySongItem, index: Int, entryID: UUID, timeline: PlaybackTimelineAnchor)? {
        guard hasCurrent else { return nil }
        if let destination = activeAutoMixDestination {
            let entry = occurrences[destination.index]
            return (entry.song, destination.index, entry.id, destination.timing.incomingTimeline)
        }
        guard let entryID = currentEntryID else { return nil }
        return (current, currentIndex, entryID, timelineAnchor)
    }

    func refreshRemoteFavoriteState() {
        guard let mediaSession else { return }
        guard let target = nowPlayingTarget, let favoriteService, favoriteService.supportsFavoriteToggle else {
            mediaSession.setFavoriteState(enabled: false, isFavorite: false)
            return
        }
        if let isFavorite = favoriteService.resolveFavoriteState(for: target.song) {
            mediaSession.setFavoriteState(enabled: true, isFavorite: isFavorite)
        } else {
            mediaSession.setFavoriteState(enabled: false, isFavorite: false)
        }
    }

    func toggleCurrentFavoriteFromRemote() {
        guard let target = nowPlayingTarget, let favoriteService, favoriteService.supportsFavoriteToggle else { return }
        favoriteService.toggleFavorite(for: target.song)
        refreshRemoteFavoriteState()
    }

    func updateRemoteCommandAvailability() {
        mediaSession?.setCanSkipForward(canSkipForward)
        refreshRemoteFavoriteState()
    }

    var mediaSessionPublishCountForTesting: Int { mediaSession?.publishCount ?? 0 }

    func clearSystemNowPlayingInfo() {
        bufferingPublishTask?.cancel()
        bufferingPublishTask = nil
        lastPublishedPlaybackRate = nil
        lastPublishedEntryID = nil
        let center = MPNowPlayingInfoCenter.default()
        if mediaSession != nil || center.nowPlayingInfo != nil {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
        }
    }

    private func isTransientMidTrackBuffering(playbackRate: Double, entryID: UUID) -> Bool {
        guard playbackRate == 0,
              hasCurrent,
              activeAutoMixDestination == nil,
              entryID == lastPublishedEntryID,
              (lastPublishedPlaybackRate ?? 0) > 0,
              isPlaying,
              !resolvingResource,
              !retryingPlayback,
              let audio,
              audio.isPlaying,
              audio.isLoading,
              audio.error == nil else {
            return false
        }
        return true
    }

    func updateNowPlaying(allowBufferingGrace: Bool = true) {
        defer { widgetStateObserver?.playbackStateDidChangeForWidget() }
        guard let target = nowPlayingTarget else {
            clearSystemNowPlayingInfo()
            return
        }
        guard let mediaSession else {
            bufferingPublishTask?.cancel()
            bufferingPublishTask = nil
            return
        }
        let playbackRate = target.timeline.rate
        if allowBufferingGrace, isTransientMidTrackBuffering(playbackRate: playbackRate, entryID: target.entryID) {
            if bufferingPublishTask == nil {
                let entry = target.entryID
                let delay = bufferingPublishGracePeriod
                bufferingPublishTask = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.bufferingPublishTask = nil
                    guard self.nowPlayingTarget?.entryID == entry else { return }
                    self.updateNowPlaying(allowBufferingGrace: false)
                }
            }
            mediaSession.setCanSkipForward(canSkipForward)
            refreshRemoteFavoriteState()
            return
        }
        bufferingPublishTask?.cancel()
        bufferingPublishTask = nil
        lastPublishedPlaybackRate = playbackRate
        lastPublishedEntryID = target.entryID
        let targetDuration = target.timeline.duration > 0 ? target.timeline.duration : duration
        let immersiveEnabled = UserDefaults.standard.bool(forKey: AppDefaultsKey.immersiveModeEnabled)
        mediaSession.update(
            .init(id: target.song.id, title: target.song.title, artist: target.song.artist, album: target.song.album,
                  artwork: target.song.artworkData, artworkURL: target.song.artworkURL,
                  queueIndex: target.index, queueCount: occurrences.count,
                  immersiveLockScreenArtwork: immersiveEnabled),
            elapsed: target.timeline.elapsed(),
            duration: targetDuration,
            playbackRate: playbackRate
        )
        let adjacentHints = adjacentArtworkHintsForNowPlaying(around: target.index)
        mediaSession.preloadAdjacentArtwork(adjacentHints, immersiveLockScreenArtwork: immersiveEnabled)
        mediaSession.setCanSkipForward(canSkipForward)
        refreshRemoteFavoriteState()
    }

    func refreshAdjacentArtworkPreload() {
        guard let mediaSession, let target = nowPlayingTarget else { return }
        let immersiveEnabled = UserDefaults.standard.bool(forKey: AppDefaultsKey.immersiveModeEnabled)
        let adjacentHints = adjacentArtworkHintsForNowPlaying(around: target.index)
        mediaSession.preloadAdjacentArtwork(adjacentHints, immersiveLockScreenArtwork: immersiveEnabled)
    }

    private func adjacentArtworkHintsForNowPlaying(around anchorIndex: Int) -> [PlaybackMediaSession.ArtworkHint] {
        guard occurrences.count > 1 else { return [] }
        var indices: [Int] = []
        func appendIndex(_ index: Int) {
            guard occurrences.indices.contains(index), index != anchorIndex, !indices.contains(index) else { return }
            indices.append(index)
        }
        if anchorIndex == currentIndex, let nextIndex = nextPlaybackIndex {
            appendIndex(nextIndex)
            appendIndex(nextIndex + 1)
        } else {
            appendIndex(anchorIndex + 1)
            appendIndex(anchorIndex + 2)
        }
        if anchorIndex > 0 {
            appendIndex(anchorIndex - 1)
        } else if repeatMode == .all {
            appendIndex(occurrences.count - 1)
        }
        return indices.map { index in
            let song = occurrences[index].song
            return PlaybackMediaSession.ArtworkHint(artwork: song.artworkData, artworkURL: song.artworkURL)
        }
    }
}
