import Foundation
import MediaPlayer

extension NowPlayingModel {
    func refreshRemoteFavoriteState() {
        guard let mediaSession else { return }
        guard hasCurrent, toggleFavoriteAction != nil else {
            mediaSession.setFavoriteState(enabled: false, isFavorite: false)
            return
        }
        if let resolveFavoriteState {
            if let isFavorite = resolveFavoriteState(current) {
                mediaSession.setFavoriteState(enabled: true, isFavorite: isFavorite)
            } else {
                mediaSession.setFavoriteState(enabled: false, isFavorite: false)
            }
        } else {
            mediaSession.setFavoriteState(enabled: true, isFavorite: current.isFavorite)
        }
    }

    func toggleCurrentFavoriteFromRemote() {
        guard hasCurrent, let toggleFavoriteAction else { return }
        toggleFavoriteAction(current)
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

    private func isTransientMidTrackBuffering(playbackRate: Double) -> Bool {
        guard playbackRate == 0,
              hasCurrent,
              let entry = currentEntryID,
              entry == lastPublishedEntryID,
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
        defer { onWidgetStateChange?() }
        guard hasCurrent else {
            clearSystemNowPlayingInfo()
            return
        }
        guard let mediaSession else {
            bufferingPublishTask?.cancel()
            bufferingPublishTask = nil
            return
        }
        let playbackRate = timelineAnchor.rate
        if allowBufferingGrace, isTransientMidTrackBuffering(playbackRate: playbackRate) {
            if bufferingPublishTask == nil {
                let entry = currentEntryID
                let delay = bufferingPublishGracePeriod
                bufferingPublishTask = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    self.bufferingPublishTask = nil
                    guard self.currentEntryID == entry else { return }
                    self.updateNowPlaying(allowBufferingGrace: false)
                }
            }
            refreshRemoteFavoriteState()
            return
        }
        bufferingPublishTask?.cancel()
        bufferingPublishTask = nil
        lastPublishedPlaybackRate = playbackRate
        lastPublishedEntryID = currentEntryID
        mediaSession.update(
            .init(id: current.id, title: current.title, artist: current.artist, album: current.album,
                  artwork: current.artworkData, artworkURL: current.artworkURL,
                  queueIndex: currentIndex, queueCount: occurrences.count),
            elapsed: liveElapsed,
            duration: duration,
            playbackRate: playbackRate
        )
        refreshRemoteFavoriteState()
    }
}
