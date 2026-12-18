import ImageIO
import MediaPlayer
import UIKit

@MainActor final class PlaybackMediaSession {
    private nonisolated static let artworkMaxPixels = 1024
    private nonisolated static let playingElapsedDriftTolerance: Double = 0.5
    private nonisolated static let pausedElapsedDriftTolerance: Double = 0.05

    struct Metadata {
        var id: String = ""
        var title: String
        var artist: String
        var album: String
        var artwork: Data?
        var artworkURL: URL? = nil
        var queueIndex: Int? = nil
        var queueCount: Int? = nil
    }

    private struct PublishedSnapshot {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: Double
        var playbackRate: Double
        var queueIndex: Int?
        var queueCount: Int?
        var anchorElapsed: Double
        var anchorUptime: TimeInterval

        func expectedElapsed(at uptime: TimeInterval) -> Double {
            guard playbackRate > 0 else { return anchorElapsed }
            let delta = max(0, uptime - anchorUptime)
            let projected = anchorElapsed + delta * playbackRate
            return duration > 0 ? min(duration, projected) : projected
        }

        func matchesContent(
            id: String,
            title: String,
            artist: String,
            album: String,
            duration: Double,
            playbackRate: Double,
            queueIndex: Int?,
            queueCount: Int?
        ) -> Bool {
            self.id == id
                && self.title == title
                && self.artist == artist
                && self.album == album
                && abs(self.duration - duration) < 0.05
                && (self.playbackRate == 0) == (playbackRate == 0)
                && abs(self.playbackRate - playbackRate) < 0.02
                && self.queueIndex == queueIndex
                && self.queueCount == queueCount
        }
    }

    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkDataCount: Int?
    private var artworkDataHash: Int?
    private var artwork: MPMediaItemArtwork?
    private var artworkURL: URL?
    private var artworkTask: Task<Void, Never>?
    private var lastCanSkipForward: Bool?
    private var lastCanFavorite: Bool?
    private var lastIsFavorite: Bool?
    private var lastPublished: PublishedSnapshot?
    private var lastPublishedPlaybackState: MPNowPlayingPlaybackState?
    private(set) var publishCount: Int = 0

    init(play: @escaping @MainActor () -> Void, pause: @escaping @MainActor () -> Void,
         togglePlayPause: (@MainActor () -> Void)? = nil,
         next: @escaping @MainActor () -> Void, previous: @escaping @MainActor () -> Void,
         seek: @escaping @MainActor (Double) -> Void,
         toggleFavorite: (@MainActor () -> Void)? = nil) {
        let center = MPRemoteCommandCenter.shared()
        var commands: [(MPRemoteCommand, @MainActor () -> Void)] = [
            (center.playCommand, play), (center.pauseCommand, pause),
            (center.nextTrackCommand, next), (center.previousTrackCommand, previous)
        ]
        if let togglePlayPause { commands.append((center.togglePlayPauseCommand, togglePlayPause)) }
        for (command, action) in commands {
            let target = command.addTarget { _ in Task { @MainActor in action() }; return .success }
            targets.append((command, target))
        }
        let target = center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor in seek(position) }
            return .success
        }
        targets.append((center.changePlaybackPositionCommand, target))
        center.likeCommand.localizedTitle = "喜爱"
        center.likeCommand.localizedShortTitle = "喜爱"
        if let toggleFavorite {
            let likeTarget = center.likeCommand.addTarget { _ in
                Task { @MainActor in toggleFavorite() }
                return .success
            }
            targets.append((center.likeCommand, likeTarget))
        }
        setCanSkipForward(false)
        setFavoriteState(enabled: false, isFavorite: false)
    }

    func setCanSkipForward(_ enabled: Bool) {
        guard lastCanSkipForward != enabled else { return }
        lastCanSkipForward = enabled
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = enabled
    }

    func setFavoriteState(enabled: Bool, isFavorite: Bool) {
        let active = enabled && isFavorite
        guard lastCanFavorite != enabled || lastIsFavorite != active else { return }
        lastCanFavorite = enabled
        lastIsFavorite = active
        let command = MPRemoteCommandCenter.shared().likeCommand
        command.isEnabled = enabled
        command.isActive = active
    }

    func update(_ metadata: Metadata, elapsed: Double, duration: Double, playing: Bool) {
        update(metadata, elapsed: elapsed, duration: duration, playbackRate: playing ? 1 : 0)
    }

    private static func quickArtworkSignature(_ data: Data?) -> (count: Int, hash: Int)? {
        guard let data else { return nil }
        var hasher = Hasher()
        hasher.combine(data.count)
        hasher.combine(data.prefix(64))
        hasher.combine(data.suffix(64))
        return (data.count, hasher.finalize())
    }

    @concurrent
    private static func decodeArtworkThumbnail(_ data: Data) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: artworkMaxPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    private func applyDecodedArtwork(_ artwork: MPMediaItemArtwork) {
        self.artwork = artwork
        let center = MPNowPlayingInfoCenter.default()
        guard var info = center.nowPlayingInfo else { return }
        if var last = lastPublished {
            let now = ProcessInfo.processInfo.systemUptime
            let currentElapsed = last.expectedElapsed(at: now)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentElapsed
            last.anchorElapsed = currentElapsed
            last.anchorUptime = now
            lastPublished = last
        }
        info[MPMediaItemPropertyArtwork] = artwork
        center.nowPlayingInfo = info
    }

    func update(_ metadata: Metadata, elapsed: Double, duration: Double, playbackRate: Double) {
        let sig = Self.quickArtworkSignature(metadata.artwork)
        let dataChanged = sig?.count != artworkDataCount || sig?.hash != artworkDataHash
        let artworkChanged = dataChanged || artworkURL != metadata.artworkURL
        if artworkChanged {
            artworkTask?.cancel()
            artworkURL = metadata.artworkURL
            artworkDataCount = sig?.count
            artworkDataHash = sig?.hash
            artwork = nil
            if let url = metadata.artworkURL {
                artworkTask = Task { [weak self] in
                    guard let image = await LocalArtworkImages.load(url, pixels: Self.artworkMaxPixels), !Task.isCancelled,
                          let self, self.artworkURL == url else { return }
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                    self.applyDecodedArtwork(artwork)
                }
            } else if let data = metadata.artwork {
                let targetCount = sig?.count
                let targetHash = sig?.hash
                artworkTask = Task { [weak self] in
                    guard let image = await Self.decodeArtworkThumbnail(data), !Task.isCancelled,
                          let self, self.artworkURL == nil,
                          self.artworkDataCount == targetCount, self.artworkDataHash == targetHash else { return }
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                    self.applyDecodedArtwork(artwork)
                }
            }
        }
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeRate = playbackRate.isFinite ? max(0, playbackRate) : 0
        let validQueue: (index: Int, count: Int)? = if let queueIndex = metadata.queueIndex,
                                                       let queueCount = metadata.queueCount,
                                                       queueCount > 0, queueIndex >= 0, queueIndex < queueCount {
            (queueIndex, queueCount)
        } else {
            nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        let center = MPNowPlayingInfoCenter.default()
        if !artworkChanged,
           center.nowPlayingInfo != nil,
           let last = lastPublished,
           last.matchesContent(
               id: metadata.id,
               title: metadata.title,
               artist: metadata.artist,
               album: metadata.album,
               duration: safeDuration,
               playbackRate: safeRate,
               queueIndex: validQueue?.index,
               queueCount: validQueue?.count
           ) {
            let tolerance = safeRate > 0 ? Self.playingElapsedDriftTolerance : Self.pausedElapsedDriftTolerance
            if abs(safeElapsed - last.expectedElapsed(at: now)) < tolerance {
                return
            }
        }
        var info: [String: Any] = [MPMediaItemPropertyTitle: metadata.title,
            MPMediaItemPropertyArtist: metadata.artist, MPMediaItemPropertyAlbumTitle: metadata.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: safeElapsed,
            MPMediaItemPropertyPlaybackDuration: safeDuration,
            MPNowPlayingInfoPropertyPlaybackRate: safeRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue]
        if !metadata.id.isEmpty {
            info[MPNowPlayingInfoPropertyExternalContentIdentifier] = metadata.id
        }
        if let validQueue {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = validQueue.index
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = validQueue.count
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        center.nowPlayingInfo = info
        let targetState: MPNowPlayingPlaybackState = safeRate > 0 ? .playing : .paused
        if lastPublishedPlaybackState != targetState || center.playbackState != targetState {
            center.playbackState = targetState
            lastPublishedPlaybackState = targetState
        }
        lastPublished = PublishedSnapshot(
            id: metadata.id,
            title: metadata.title,
            artist: metadata.artist,
            album: metadata.album,
            duration: safeDuration,
            playbackRate: safeRate,
            queueIndex: validQueue?.index,
            queueCount: validQueue?.count,
            anchorElapsed: safeElapsed,
            anchorUptime: now
        )
        publishCount += 1
    }
    func shutdown() {
        setCanSkipForward(false)
        setFavoriteState(enabled: false, isFavorite: false)
        artworkTask?.cancel(); artworkTask = nil; artworkURL = nil
        targets.forEach { $0.0.removeTarget($0.1) }; targets.removeAll()
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        artwork = nil; artworkDataCount = nil; artworkDataHash = nil
        lastCanSkipForward = nil; lastCanFavorite = nil; lastIsFavorite = nil
        lastPublished = nil; lastPublishedPlaybackState = nil
    }
}
