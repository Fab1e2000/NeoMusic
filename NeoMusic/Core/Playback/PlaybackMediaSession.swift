import ImageIO
import MediaPlayer
import UIKit

@MainActor final class PlaybackMediaSession {
    struct Metadata {
        var title: String
        var artist: String
        var album: String
        var artwork: Data?
        var artworkURL: URL? = nil
    }
    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkDataCount: Int?
    private var artworkDataHash: Int?
    private var artwork: MPMediaItemArtwork?
    private var artworkURL: URL?
    private var artworkTask: Task<Void, Never>?
    private var lastCanSkipForward: Bool?

    init(play: @escaping @MainActor () -> Void, pause: @escaping @MainActor () -> Void,
         next: @escaping @MainActor () -> Void, previous: @escaping @MainActor () -> Void,
         seek: @escaping @MainActor (Double) -> Void) {
        let center = MPRemoteCommandCenter.shared()
        for (command, action) in [(center.playCommand, play), (center.pauseCommand, pause),
                                  (center.nextTrackCommand, next), (center.previousTrackCommand, previous)] {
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
        setCanSkipForward(false)
    }

    func setCanSkipForward(_ enabled: Bool) {
        guard lastCanSkipForward != enabled else { return }
        lastCanSkipForward = enabled
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = enabled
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
            kCGImageSourceThumbnailMaxPixelSize: 512,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    func update(_ metadata: Metadata, elapsed: Double, duration: Double, playbackRate: Double) {
        let sig = Self.quickArtworkSignature(metadata.artwork)
        let dataChanged = sig?.count != artworkDataCount || sig?.hash != artworkDataHash
        if dataChanged || artworkURL != metadata.artworkURL {
            artworkTask?.cancel()
            artworkURL = metadata.artworkURL
            artworkDataCount = sig?.count
            artworkDataHash = sig?.hash
            artwork = nil
            if let url = metadata.artworkURL {
                artworkTask = Task { [weak self] in
                    guard let image = await LocalArtworkImages.load(url, pixels: 512), !Task.isCancelled,
                          let self, self.artworkURL == url else { return }
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                    self.artwork = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] = artwork
                }
            } else if let data = metadata.artwork {
                let targetCount = sig?.count
                let targetHash = sig?.hash
                artworkTask = Task { [weak self] in
                    guard let image = await Self.decodeArtworkThumbnail(data), !Task.isCancelled,
                          let self, self.artworkURL == nil,
                          self.artworkDataCount == targetCount, self.artworkDataHash == targetHash else { return }
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                    self.artwork = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] = artwork
                }
            }
        }
        var info: [String: Any] = [MPMediaItemPropertyTitle: metadata.title,
            MPMediaItemPropertyArtist: metadata.artist, MPMediaItemPropertyAlbumTitle: metadata.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed.isFinite ? elapsed : 0,
            MPMediaItemPropertyPlaybackDuration: duration.isFinite ? duration : 0,
            MPNowPlayingInfoPropertyPlaybackRate: playbackRate.isFinite ? max(0, playbackRate) : 0]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func shutdown() {
        setCanSkipForward(false)
        artworkTask?.cancel(); artworkTask = nil; artworkURL = nil
        targets.forEach { $0.0.removeTarget($0.1) }; targets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        artwork = nil; artworkDataCount = nil; artworkDataHash = nil; lastCanSkipForward = nil
    }
}
