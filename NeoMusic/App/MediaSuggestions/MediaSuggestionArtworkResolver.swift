import Foundation
import FrontAMCore

enum MediaSuggestionArtworkResolver {
    static let targetPixelSize = 384

    @MainActor
    static func artworkInput(
        from artwork: Artwork,
        playlistID: String? = nil,
        playlistLibrary: PlaylistLibrary? = nil
    ) -> MediaSuggestionArtworkInput {
        if let playlistID, let data = playlistLibrary?.customArtworkData(for: playlistID), !data.isEmpty {
            return .customPlaylist(playlistID)
        }
        switch artwork {
        case .file(let url):
            return url.isFileURL ? .file(url) : .none
        case .deferred(let id, _):
            if let resolved = LocalArtworkImages.resolvedURL(for: id), resolved.isFileURL {
                return .file(resolved)
            }
            return .deferred(id)
        case .image:
            if let playlistID, let data = playlistLibrary?.customArtworkData(for: playlistID), !data.isEmpty {
                return .customPlaylist(playlistID)
            }
            return .none
        default:
            return .none
        }
    }

    @MainActor
    static func fallbackSongArtworkInput(from songs: [LibrarySongItem]) -> MediaSuggestionArtworkInput {
        for song in songs.prefix(8) {
            if let data = song.artworkData, !data.isEmpty {
                return .data(data)
            }
            if case .file(let url) = song.artwork, url.isFileURL {
                return .file(url)
            }
            if let url = song.artworkURL, url.isFileURL {
                return .file(url)
            }
            if case .deferred(let id, _) = song.artwork {
                if let resolved = LocalArtworkImages.resolvedURL(for: id), resolved.isFileURL {
                    return .file(resolved)
                }
                return .deferred(id)
            }
        }
        return .none
    }

    @MainActor
    static func resolveJPEGData(
        primary: MediaSuggestionArtworkInput,
        fallback: MediaSuggestionArtworkInput,
        runtime: AppRuntime,
        onDeferredArtworkReady: @escaping @MainActor () -> Void
    ) async -> Data? {
        if let data = await resolveSingle(primary, runtime: runtime, onDeferredArtworkReady: onDeferredArtworkReady) {
            return data
        }
        if fallback != .none, fallback != primary {
            return await resolveSingle(fallback, runtime: runtime, onDeferredArtworkReady: onDeferredArtworkReady)
        }
        return nil
    }

    @MainActor
    private static func resolveSingle(
        _ input: MediaSuggestionArtworkInput,
        runtime: AppRuntime,
        onDeferredArtworkReady: @escaping @MainActor () -> Void
    ) async -> Data? {
        switch input {
        case .none:
            return nil
        case .data(let raw):
            return await compress(rawData: raw)
        case .customPlaylist(let id):
            guard let raw = runtime.container.playlistLibrary.customArtworkData(for: id), !raw.isEmpty else {
                return nil
            }
            return await compress(rawData: raw)
        case .file(let url):
            return await compress(fileURL: url)
        case .deferred(let id):
            if let resolved = LocalArtworkImages.resolvedURL(for: id), resolved.isFileURL,
               let compressed = await compress(fileURL: resolved) {
                return compressed
            }
            if let cached = await runtime.resolveArtworkFile(for: id, cachedOnly: true), cached.isFileURL,
               let compressed = await compress(fileURL: cached) {
                return compressed
            }
            if let radarTheme = RadarPlaylistArtworkStore.theme(forDeferredArtworkID: id) {
                let generated = await RadarPlaylistArtworkStore.ensureCardFile(for: radarTheme)
                if let compressed = await compress(fileURL: generated) {
                    return compressed
                }
            }
            runtime.requestArtwork(for: id)
            Task { @MainActor [weak runtime] in
                guard let runtime else { return }
                if let fetched = await runtime.resolveArtworkFile(for: id, cachedOnly: false), fetched.isFileURL {
                    onDeferredArtworkReady()
                }
            }
            return nil
        }
    }

    @concurrent
    static func compress(fileURL: URL) async -> Data? {
        guard let raw = try? Data(contentsOf: fileURL, options: .mappedIfSafe), !raw.isEmpty else {
            return nil
        }
        return NowPlayingWidgetCoordinator.makeThumbnailJPEG(from: raw, maxPixelSize: targetPixelSize)
    }

    @concurrent
    static func compress(rawData: Data) async -> Data? {
        guard !rawData.isEmpty else { return nil }
        return NowPlayingWidgetCoordinator.makeThumbnailJPEG(from: rawData, maxPixelSize: targetPixelSize)
    }
}
