import ImageIO
import MediaPlayer
import UIKit

@MainActor final class PlaybackMediaSession {
    private nonisolated static let artworkMaxPixels = 1600
    private nonisolated static let extended3x4Size = CGSize(width: 1200, height: 1600)
    private nonisolated static let maxPreloadedCovers = 6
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
        var immersiveLockScreenArtwork: Bool = false
    }

    struct ArtworkHint {
        var artwork: Data?
        var artworkURL: URL?
    }

    private enum ArtworkSourceKey: Hashable {
        case url(URL)
        case data(count: Int, hash: Int)
    }

    private struct CachedCover {
        var image: UIImage
        var cropped3x4: UIImage?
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
        var immersiveLockScreenArtwork: Bool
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
            queueCount: Int?,
            immersiveLockScreenArtwork: Bool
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
                && self.immersiveLockScreenArtwork == immersiveLockScreenArtwork
        }
    }

    private var targets: [(MPRemoteCommand, Any)] = []
    private var artworkDataCount: Int?
    private var artworkDataHash: Int?
    private var decodedImage: UIImage?
    private var artwork: MPMediaItemArtwork?
    private var animatedArtwork: MPMediaItemAnimatedArtwork?
    private var artworkURL: URL?
    private var artworkDecodeTask: Task<UIImage?, Never>?
    private var artworkApplyTask: Task<Void, Never>?
    private var animatedArtworkTask: Task<UIImage?, Never>?
    private var preloadTask: Task<Void, Never>?
    private var preloadedCovers: [ArtworkSourceKey: CachedCover] = [:]
    private var preloadedOrder: [ArtworkSourceKey] = []
    private var lastPreloadKeys: [ArtworkSourceKey] = []
    private var lastPreloadImmersive: Bool = false
    private var artworkGeneration: Int = 0
    private let artworkSessionNonce = String(UUID().uuidString.prefix(8))
    private var lastImmersiveLockScreenArtwork: Bool = false
    private var hasLoggedAnimatedSupport: Bool = false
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

    private static func artworkSourceKey(url: URL?, dataSignature: (count: Int, hash: Int)?) -> ArtworkSourceKey? {
        if let url { return .url(url) }
        if let dataSignature { return .data(count: dataSignature.count, hash: dataSignature.hash) }
        return nil
    }

    private func storePreloadedCover(_ cover: CachedCover, for key: ArtworkSourceKey) {
        if let existing = preloadedCovers[key] {
            preloadedCovers[key] = CachedCover(
                image: cover.image,
                cropped3x4: cover.cropped3x4 ?? existing.cropped3x4
            )
            preloadedOrder.removeAll { $0 == key }
            preloadedOrder.append(key)
        } else {
            preloadedCovers[key] = cover
            preloadedOrder.append(key)
            while preloadedOrder.count > Self.maxPreloadedCovers {
                let evicted = preloadedOrder.removeFirst()
                preloadedCovers.removeValue(forKey: evicted)
            }
        }
    }

    func waitForArtworkPreloadForTesting() async {
        await preloadTask?.value
    }

    func preloadAdjacentArtwork(_ hints: [ArtworkHint], immersiveLockScreenArtwork: Bool) {
        var resolved: [(key: ArtworkSourceKey, url: URL?, data: Data?)] = []
        var seen: Set<ArtworkSourceKey> = []
        for hint in hints {
            let sig = Self.quickArtworkSignature(hint.artwork)
            guard let key = Self.artworkSourceKey(url: hint.artworkURL, dataSignature: sig),
                  seen.insert(key).inserted else { continue }
            resolved.append((key, hint.artworkURL, hint.artwork))
        }
        let keys = resolved.map(\.key)
        guard keys != lastPreloadKeys || immersiveLockScreenArtwork != lastPreloadImmersive else { return }
        lastPreloadKeys = keys
        lastPreloadImmersive = immersiveLockScreenArtwork
        preloadTask?.cancel()
        guard !resolved.isEmpty else { preloadTask = nil; return }

        preloadTask = Task(priority: .utility) { [weak self] in
            for item in resolved {
                guard !Task.isCancelled, let self else { return }
                if let existing = self.preloadedCovers[item.key],
                   !immersiveLockScreenArtwork || existing.cropped3x4 != nil {
                    continue
                }
                let loadedImage: UIImage?
                if let existing = self.preloadedCovers[item.key] {
                    loadedImage = existing.image
                } else if let url = item.url {
                    if let cached = LocalArtworkImages.cachedExactOrLarger(url, pixels: Self.artworkMaxPixels) {
                        loadedImage = cached
                    } else {
                        loadedImage = await LocalArtworkImages.load(url, pixels: Self.artworkMaxPixels)
                    }
                } else if let data = item.data {
                    loadedImage = await Self.decodeArtworkThumbnail(data)
                } else {
                    loadedImage = nil
                }
                guard !Task.isCancelled, let loadedImage else { continue }
                let cropped: UIImage? = immersiveLockScreenArtwork
                    ? await Self.renderExtended3x4Artwork(from: loadedImage)
                    : nil
                guard !Task.isCancelled else { return }
                self.storePreloadedCover(CachedCover(image: loadedImage, cropped3x4: cropped), for: item.key)
            }
        }
    }

    nonisolated static func renderExtended3x4ArtworkSync(from sourceImage: UIImage) -> UIImage? {
        let targetSize = extended3x4Size
        let sourceSize = CGSize(
            width: sourceImage.size.width * sourceImage.scale,
            height: sourceImage.size.height * sourceImage.scale
        )
        guard sourceSize.width > 0, sourceSize.height > 0 else { return nil }

        let scale = max(targetSize.width / sourceSize.width, targetSize.height / sourceSize.height)
        let drawSize = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
        let drawRect = CGRect(
            x: (targetSize.width - drawSize.width) * 0.5,
            y: (targetSize.height - drawSize.height) * 0.5,
            width: drawSize.width,
            height: drawSize.height
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            ctx.cgContext.interpolationQuality = .high
            sourceImage.draw(in: drawRect)
        }
    }

    @concurrent
    static func renderExtended3x4Artwork(from sourceImage: UIImage) async -> UIImage? {
        renderExtended3x4ArtworkSync(from: sourceImage)
    }

    nonisolated static func makeSynchronousStatic3x4AnimatedArtwork(
        id: String,
        previewImage: UIImage
    ) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(
            artworkID: id,
            previewImageRequestHandler: { requestedSize, completion in
                AppLogger.playback.notice(
                    "nowplaying.3x4.preview sync=true requested=\(Int(requestedSize.width))x\(Int(requestedSize.height))"
                )
                completion(previewImage)
            },
            videoAssetFileURLRequestHandler: { _, completion in
                completion(nil)
            }
        )
    }

    nonisolated static func makeStatic3x4AnimatedArtwork(
        id: String,
        previewTask: Task<UIImage?, Never>
    ) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(
            artworkID: id,
            previewImageRequestHandler: { requestedSize in
                let image = await previewTask.value
                AppLogger.playback.notice(
                    "nowplaying.3x4.preview sync=false requested=\(Int(requestedSize.width))x\(Int(requestedSize.height)) ready=\(image != nil)"
                )
                return image
            },
            videoAssetFileURLRequestHandler: { _ in
                nil
            }
        )
    }

    private func republishArtworkToCenter() {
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
        if let artwork {
            info[MPMediaItemPropertyArtwork] = artwork
        } else {
            info.removeValue(forKey: MPMediaItemPropertyArtwork)
        }
        if lastImmersiveLockScreenArtwork, let animatedArtwork {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = animatedArtwork
        } else {
            info.removeValue(forKey: MPNowPlayingInfoProperty3x4AnimatedArtwork)
        }
        center.nowPlayingInfo = info
    }

    private func attachAnimatedArtwork(
        from decodeTask: Task<UIImage?, Never>,
        generation: Int,
        trackID: String
    ) {
        animatedArtworkTask?.cancel()
        let previewTask = Task<UIImage?, Never> {
            guard let image = await decodeTask.value, !Task.isCancelled else { return nil }
            return await Self.renderExtended3x4Artwork(from: image)
        }
        animatedArtworkTask = previewTask
        let artworkID = "neomusic.crop3x4.\(artworkSessionNonce).\(trackID.isEmpty ? "track" : trackID).\(generation)"
        animatedArtwork = Self.makeStatic3x4AnimatedArtwork(id: artworkID, previewTask: previewTask)
    }

    func update(_ metadata: Metadata, elapsed: Double, duration: Double, playbackRate: Double) {
        if !hasLoggedAnimatedSupport {
            hasLoggedAnimatedSupport = true
            let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
            AppLogger.playback.notice("nowplaying.animated.supported_keys=\(keys.joined(separator: ","), privacy: .public)")
        }
        let sig = Self.quickArtworkSignature(metadata.artwork)
        let dataChanged = sig?.count != artworkDataCount || sig?.hash != artworkDataHash
        let artworkChanged = dataChanged || artworkURL != metadata.artworkURL
        let immersiveChanged = metadata.immersiveLockScreenArtwork != lastImmersiveLockScreenArtwork
        lastImmersiveLockScreenArtwork = metadata.immersiveLockScreenArtwork

        if artworkChanged {
            artworkDecodeTask?.cancel(); artworkDecodeTask = nil
            artworkApplyTask?.cancel(); artworkApplyTask = nil
            animatedArtworkTask?.cancel(); animatedArtworkTask = nil
            artworkGeneration += 1
            let generation = artworkGeneration
            let trackID = metadata.id
            artworkURL = metadata.artworkURL
            artworkDataCount = sig?.count
            artworkDataHash = sig?.hash
            decodedImage = nil
            artwork = nil
            animatedArtwork = nil

            let sourceKey = Self.artworkSourceKey(url: metadata.artworkURL, dataSignature: sig)
            let preloaded = sourceKey.flatMap { preloadedCovers[$0] }
            let memoryCachedImage: UIImage? = if let preloaded {
                preloaded.image
            } else if let url = metadata.artworkURL {
                LocalArtworkImages.cachedExactOrLarger(url, pixels: Self.artworkMaxPixels)
            } else {
                nil
            }

            if let readyImage = memoryCachedImage {
                decodedImage = readyImage
                artwork = MPMediaItemArtwork(boundsSize: readyImage.size) { @Sendable _ in readyImage }
                if metadata.immersiveLockScreenArtwork {
                    let cropped = preloaded?.cropped3x4 ?? Self.renderExtended3x4ArtworkSync(from: readyImage)
                    if let sourceKey {
                        storePreloadedCover(CachedCover(image: readyImage, cropped3x4: cropped), for: sourceKey)
                    }
                    if let cropped {
                        let artworkID = "neomusic.crop3x4.\(artworkSessionNonce).\(trackID.isEmpty ? "track" : trackID).\(generation)"
                        animatedArtwork = Self.makeSynchronousStatic3x4AnimatedArtwork(id: artworkID, previewImage: cropped)
                    }
                } else if let sourceKey {
                    storePreloadedCover(CachedCover(image: readyImage, cropped3x4: preloaded?.cropped3x4), for: sourceKey)
                }
            } else {
                var decodeTask: Task<UIImage?, Never>?
                if let url = metadata.artworkURL {
                    decodeTask = Task { await LocalArtworkImages.load(url, pixels: Self.artworkMaxPixels) }
                } else if let data = metadata.artwork {
                    decodeTask = Task { await Self.decodeArtworkThumbnail(data) }
                }

                if let decodeTask {
                    artworkDecodeTask = decodeTask
                    if metadata.immersiveLockScreenArtwork {
                        attachAnimatedArtwork(from: decodeTask, generation: generation, trackID: trackID)
                    }
                    let previewTask = animatedArtworkTask
                    artworkApplyTask = Task { [weak self] in
                        let image = await decodeTask.value
                        let cropped = await previewTask?.value
                        guard !Task.isCancelled, let self, self.artworkGeneration == generation else { return }
                        if let image {
                            self.decodedImage = image
                            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
                            if let sourceKey {
                                self.storePreloadedCover(CachedCover(image: image, cropped3x4: cropped), for: sourceKey)
                            }
                        } else {
                            self.decodedImage = nil
                            self.artwork = nil
                            self.animatedArtworkTask?.cancel()
                            self.animatedArtworkTask = nil
                            self.animatedArtwork = nil
                        }
                        self.republishArtworkToCenter()
                    }
                }
            }
        } else if immersiveChanged {
            if metadata.immersiveLockScreenArtwork {
                if let decodedImage {
                    let sourceKey = Self.artworkSourceKey(url: metadata.artworkURL, dataSignature: sig)
                    let cropped = sourceKey.flatMap { preloadedCovers[$0]?.cropped3x4 }
                        ?? Self.renderExtended3x4ArtworkSync(from: decodedImage)
                    if let sourceKey {
                        storePreloadedCover(CachedCover(image: decodedImage, cropped3x4: cropped), for: sourceKey)
                    }
                    if let cropped {
                        let artworkID = "neomusic.crop3x4.\(artworkSessionNonce).\(metadata.id.isEmpty ? "track" : metadata.id).\(artworkGeneration)"
                        animatedArtwork = Self.makeSynchronousStatic3x4AnimatedArtwork(id: artworkID, previewImage: cropped)
                    }
                } else if let decodeTask = artworkDecodeTask {
                    attachAnimatedArtwork(from: decodeTask, generation: artworkGeneration, trackID: metadata.id)
                }
            } else {
                animatedArtworkTask?.cancel()
                animatedArtworkTask = nil
                animatedArtwork = nil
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
           !immersiveChanged,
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
               queueCount: validQueue?.count,
               immersiveLockScreenArtwork: metadata.immersiveLockScreenArtwork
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
        if metadata.immersiveLockScreenArtwork, let animatedArtwork {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = animatedArtwork
        }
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
            immersiveLockScreenArtwork: metadata.immersiveLockScreenArtwork,
            anchorElapsed: safeElapsed,
            anchorUptime: now
        )
        publishCount += 1
    }
    func shutdown() {
        setCanSkipForward(false)
        setFavoriteState(enabled: false, isFavorite: false)
        artworkDecodeTask?.cancel(); artworkDecodeTask = nil; artworkURL = nil
        artworkApplyTask?.cancel(); artworkApplyTask = nil
        animatedArtworkTask?.cancel(); animatedArtworkTask = nil
        preloadTask?.cancel(); preloadTask = nil
        preloadedCovers.removeAll(); preloadedOrder.removeAll()
        lastPreloadKeys.removeAll(); lastPreloadImmersive = false
        targets.forEach { $0.0.removeTarget($0.1) }; targets.removeAll()
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        decodedImage = nil; artwork = nil; animatedArtwork = nil
        artworkDataCount = nil; artworkDataHash = nil
        lastImmersiveLockScreenArtwork = false
        lastCanSkipForward = nil; lastCanFavorite = nil; lastIsFavorite = nil
        lastPublished = nil; lastPublishedPlaybackState = nil
    }
}
