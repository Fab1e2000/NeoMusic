import CryptoKit
import Foundation
import FrontAMCore
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WidgetKit

@MainActor
final class NowPlayingWidgetCoordinator {
    static let shared = NowPlayingWidgetCoordinator()

    private weak var runtime: AppRuntime?
    private var debounceTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var artworkFetchTasks: [String: Task<Void, Never>] = [:]
    private var lastPublishedFingerprint: VisualFingerprint?
    private var generation: UInt64 = 0
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private struct VisualFingerprint: Equatable {
        let artworkFileName: String?
        let backdrop: NowPlayingWidgetBackdrop?

        init(_ snapshot: NowPlayingWidgetSnapshot) {
            artworkFileName = snapshot.current?.artworkFileName
            backdrop = snapshot.current?.backdrop
        }
    }

    struct TrackPublishRequest: Sendable {
        let id: String
        let title: String
        let artist: String
        let artworkFileURL: URL?
        let artworkData: Data?
        let backdrop: NowPlayingWidgetBackdrop?
    }

    func attach(runtime: AppRuntime) {
        guard self.runtime !== runtime else { return }
        self.runtime = runtime
        runtime.container.player.onWidgetStateChange = { [weak self] in
            self?.scheduleRefresh(immediate: false)
        }
        runtime.home.onWidgetContentChange = { [weak self] in
            self?.scheduleRefresh(immediate: false)
        }
        scheduleRefresh(immediate: false)
    }

    func scheduleRefresh(immediate: Bool = false) {
        guard runtime != nil else { return }
        debounceTask?.cancel()
        if immediate {
            debounceTask = nil
            startPublishTask()
            return
        }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.startPublishTask()
        }
    }

    // MARK: - Snapshot Assembly & Artwork Export

    private func startPublishTask() {
        publishTask?.cancel()
        generation &+= 1
        let expectedGeneration = generation
        publishTask = Task { [weak self] in
            await self?.publishSnapshot(expectedGeneration: expectedGeneration)
        }
    }

    private func publishSnapshot(expectedGeneration: UInt64) async {
        guard let runtime else { return }
        guard NowPlayingWidgetStore.sharedContainerURL() != nil else { return }

        beginBackgroundTask()
        defer { endBackgroundTask() }

        let player = runtime.container.player
        let sourceKind: NowPlayingWidgetSourceKind
        let currentSong: LibrarySongItem?

        if player.hasCurrent {
            sourceKind = .queue
            currentSong = player.current
        } else if let fallback = resolveFallbackSong(runtime: runtime) {
            sourceKind = fallback.kind
            currentSong = fallback.song
        } else {
            sourceKind = .empty
            currentSong = nil
        }

        let currentRequest: TrackPublishRequest?
        if let song = currentSong {
            currentRequest = await makeTrackRequest(song: song, runtime: runtime)
        } else {
            currentRequest = nil
        }

        guard !Task.isCancelled, generation == expectedGeneration else { return }

        let exported = await Self.exportSnapshot(sourceKind: sourceKind, current: currentRequest)

        guard !Task.isCancelled, generation == expectedGeneration else { return }

        let built = exported.snapshot
        let fingerprint = VisualFingerprint(built)
        guard fingerprint != lastPublishedFingerprint else { return }
        lastPublishedFingerprint = fingerprint

        if NowPlayingWidgetStore.writeSnapshot(built) {
            WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingWidgetConstants.widgetKind)
            let keepFiles = exported.keepFiles
            Task.detached(priority: .utility) {
                NowPlayingWidgetStore.pruneArtwork(keeping: keepFiles)
            }
        }
    }

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "NowPlayingWidgetSync") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func resolveFallbackSong(runtime: AppRuntime) -> (kind: NowPlayingWidgetSourceKind, song: LibrarySongItem)? {
        if let first = runtime.home.cachedDailySongsForWidget.first {
            return (.dailyFallback, first)
        }
        if let first = runtime.container.favorites.first(where: { $0.unavailabilityReason == nil }) {
            return (.favoritesFallback, first)
        }
        if let first = runtime.container.allSongs.first(where: { $0.unavailabilityReason == nil }) {
            return (.localFallback, first)
        }
        return nil
    }

    private func makeTrackRequest(song: LibrarySongItem, runtime: AppRuntime) async -> TrackPublishRequest {
        let resolvedSong = Self.preferredArtworkSong(for: song, container: runtime.container)
        var fileURL = Self.existingArtworkFile(for: resolvedSong) ?? Self.existingArtworkFile(for: song)
        var rawData: Data?

        if fileURL == nil {
            let deferredID = resolvedSong.artwork.loadID ?? song.artwork.loadID
            if let deferredID {
                if let resolved = LocalArtworkImages.resolvedURL(for: deferredID),
                   resolved.isFileURL, FileManager.default.fileExists(atPath: resolved.path) {
                    fileURL = resolved
                } else if let cached = await runtime.resolveArtworkFile(for: deferredID, cachedOnly: true),
                          cached.isFileURL, FileManager.default.fileExists(atPath: cached.path) {
                    fileURL = cached
                } else {
                    triggerArtworkFetchIfNeeded(deferredID: deferredID, runtime: runtime)
                }
            }
        }

        if fileURL == nil, let data = resolvedSong.artworkData ?? song.artworkData, !data.isEmpty {
            rawData = data
        }

        let sourceBackdrop = resolvedSong.artworkBackdrop ?? song.artworkBackdrop
        let backdrop = sourceBackdrop.map {
            NowPlayingWidgetBackdrop(red: $0.red, green: $0.green, blue: $0.blue)
        }

        return TrackPublishRequest(
            id: song.id,
            title: song.title,
            artist: song.artist,
            artworkFileURL: fileURL,
            artworkData: rawData,
            backdrop: backdrop
        )
    }

    private static func preferredArtworkSong(for song: LibrarySongItem, container: AppContainer) -> LibrarySongItem {
        container.songLibrary.song(id: song.id) ?? song
    }

    private static func existingArtworkFile(for song: LibrarySongItem) -> URL? {
        var candidates: [URL] = []
        if case .file(let url) = song.artwork { candidates.append(url) }
        if let url = song.artworkURL { candidates.append(url) }
        for url in candidates where url.isFileURL {
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            if let relocated = relocatedCacheFile(for: url) {
                return relocated
            }
        }
        return nil
    }

    private static func relocatedCacheFile(for staleURL: URL) -> URL? {
        let name = staleURL.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        if staleURL.path.contains("/NeteaseArtwork/") {
            let candidate = AppStoragePaths.neteaseArtworkCache.appending(path: name, directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private func triggerArtworkFetchIfNeeded(deferredID: String, runtime: AppRuntime) {
        guard artworkFetchTasks[deferredID] == nil else { return }
        runtime.requestArtwork(for: deferredID)
        artworkFetchTasks[deferredID] = Task { [weak self, weak runtime] in
            defer { self?.artworkFetchTasks[deferredID] = nil }
            guard let runtime else { return }
            if let resolved = await runtime.resolveArtworkFile(for: deferredID, cachedOnly: false),
               resolved.isFileURL {
                self?.scheduleRefresh(immediate: false)
            }
        }
    }

    @concurrent private static func exportSnapshot(
        sourceKind: NowPlayingWidgetSourceKind,
        current: TrackPublishRequest?
    ) async -> (snapshot: NowPlayingWidgetSnapshot, keepFiles: Set<String>) {
        var keepFiles = Set<String>()
        let artworkDir = NowPlayingWidgetStore.artworkDirectoryURL()
        if let artworkDir {
            try? FileManager.default.createDirectory(at: artworkDir, withIntermediateDirectories: true)
        }

        var builtCurrent: NowPlayingWidgetTrack?
        if let current, !Task.isCancelled {
            builtCurrent = await buildTrack(current, artworkDir: artworkDir)
            if let name = builtCurrent?.artworkFileName { keepFiles.insert(name) }
        }

        let snapshot = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion,
            updatedAt: Date(),
            sourceKind: sourceKind,
            current: builtCurrent
        )
        return (snapshot, keepFiles)
    }

    @concurrent static func buildTrack(
        _ request: TrackPublishRequest,
        artworkDir: URL?,
        colors: AlbumArtworkBackdropPreparer = .shared
    ) async -> NowPlayingWidgetTrack {
        var fileName: String?
        var backdrop = request.backdrop

        if !Task.isCancelled, let artworkDir, let sourceData = loadSourceArtworkData(request) {
            let hash = SHA256.hexDigest(of: sourceData)
            let candidateName = "\(hash.prefix(24))-384.jpg"
            let destination = artworkDir.appending(path: candidateName, directoryHint: .notDirectory)

            if FileManager.default.fileExists(atPath: destination.path) {
                fileName = candidateName
            } else if let thumbnailData = makeThumbnailJPEG(from: sourceData, maxPixelSize: 384) {
                do {
                    try thumbnailData.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    fileName = candidateName
                } catch {}
            }

            if backdrop == nil, !Task.isCancelled,
               let extracted = try? await colors.preparePrehashed(key: hash, data: sourceData) {
                backdrop = NowPlayingWidgetBackdrop(red: extracted.red, green: extracted.green, blue: extracted.blue)
            }
        }

        return NowPlayingWidgetTrack(
            id: request.id,
            title: request.title,
            artist: request.artist,
            artworkFileName: fileName,
            backdrop: backdrop
        )
    }

    private nonisolated static func loadSourceArtworkData(_ request: TrackPublishRequest) -> Data? {
        if let data = request.artworkData, !data.isEmpty { return data }
        if let url = request.artworkFileURL { return try? Data(contentsOf: url) }
        return nil
    }

    private nonisolated static func makeThumbnailJPEG(from data: Data, maxPixelSize: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let destinationProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.85
        ]
        CGImageDestinationAddImage(destination, cgImage, destinationProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }
}
