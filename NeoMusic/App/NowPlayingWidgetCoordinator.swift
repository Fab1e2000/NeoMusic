import CryptoKit
import Foundation
import FrontAMCore
import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers
import WidgetKit

/// Serializes all widget cover writes, snapshot writes, and stale-cover pruning in monotonic
/// generation order so an async cleanup task can never delete a freshly written cover image.
actor NowPlayingWidgetDiskCommitter {
    struct PreparedCover: Sendable {
        let fileName: String
        let jpegData: Data?
        let sourceData: Data?
    }

    private var latestCommittedGeneration: UInt64 = 0

    func commit(
        generation: UInt64,
        snapshot: NowPlayingWidgetSnapshot,
        cover: PreparedCover?,
        keepFiles: Set<String>,
        baseURL: URL?
    ) -> Bool {
        guard generation >= latestCommittedGeneration else { return false }
        latestCommittedGeneration = generation

        if let cover {
            guard let artworkDir = NowPlayingWidgetStore.artworkDirectoryURL(baseURL: baseURL) else {
                return false
            }
            do {
                try FileManager.default.createDirectory(at: artworkDir, withIntermediateDirectories: true)
                let destination = artworkDir.appending(path: cover.fileName, directoryHint: .notDirectory)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    guard let dataToWrite = cover.jpegData
                        ?? cover.sourceData.flatMap({ NowPlayingWidgetCoordinator.makeThumbnailJPEG(from: $0, maxPixelSize: 384) }) else {
                        return false
                    }
                    try dataToWrite.write(
                        to: destination,
                        options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                    )
                }
            } catch {
                return false
            }
        }

        guard NowPlayingWidgetStore.writeSnapshot(snapshot, baseURL: baseURL) else {
            return false
        }
        NowPlayingWidgetStore.pruneArtwork(keeping: keepFiles, baseURL: baseURL)
        return true
    }
}

@MainActor
final class NowPlayingWidgetCoordinator {
    static let shared = NowPlayingWidgetCoordinator()

    private weak var runtime: AppRuntime?
    private let baseURLOverride: URL?
    private let reloadTimelines: @MainActor @Sendable () -> Void
    private let diskCommitter = NowPlayingWidgetDiskCommitter()
    private var debounceTask: Task<Void, Never>?
    private var publishTask: Task<Void, Never>?
    private var artworkFetchTasks: [String: Task<Void, Never>] = [:]
    private var lastPublishedFingerprint: VisualFingerprint?
    private var generation: UInt64 = 0
    private var observedAccountOwnerID: String?
    private var forceNextCommit = false

    private struct VisualFingerprint: Equatable {
        let sourceKind: NowPlayingWidgetSourceKind
        let trackID: String?
        let artworkFileName: String?
        let backdrop: NowPlayingWidgetBackdrop?

        init(_ snapshot: NowPlayingWidgetSnapshot) {
            sourceKind = snapshot.sourceKind
            trackID = snapshot.current?.id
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

    init(
        baseURL: URL? = nil,
        reloadTimelines: @escaping @MainActor @Sendable () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingWidgetConstants.widgetKind)
        }
    ) {
        self.baseURLOverride = baseURL
        self.reloadTimelines = reloadTimelines
    }

    private var resolvedBaseURL: URL? {
        baseURLOverride ?? NowPlayingWidgetStore.sharedContainerURL()
    }

    func attach(runtime: AppRuntime) {
        guard self.runtime !== runtime else { return }
        self.runtime = runtime
        observedAccountOwnerID = runtime.resolvedPlaybackAccountID
        runtime.container.player.setWidgetStateObserver(self)
        runtime.home.setWidgetContentObserver(self)
        observeAccountSession()
        scheduleRefresh(immediate: false)
    }

    private func observeAccountSession() {
        guard let runtime else { return }
        let account = runtime.account
        withObservationTracking {
            _ = account.profile?.userID
            _ = account.hasRestored
            _ = account.isLoggingOut
            _ = account.validationState
            _ = account.music?.userID
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAccountSession() }
        }
        let nextOwner = runtime.resolvedPlaybackAccountID
        let loggedOut = observedAccountOwnerID != nil && nextOwner == nil
        observedAccountOwnerID = nextOwner
        if loggedOut {
            handleAccountLoggedOut()
        }
    }

    func handleAccountLoggedOut() {
        for task in artworkFetchTasks.values { task.cancel() }
        artworkFetchTasks.removeAll()
        forceNextCommit = true
        scheduleRefresh(immediate: true)
    }

    func waitForPendingPublish() async {
        if let debounceTask { await debounceTask.value }
        if let publishTask { await publishTask.value }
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

    private func startPublishTask() {
        publishTask?.cancel()
        generation &+= 1
        let expectedGeneration = generation
        let forced = forceNextCommit
        forceNextCommit = false
        publishTask = Task { [weak self] in
            await self?.publishSnapshot(expectedGeneration: expectedGeneration, forceCommit: forced)
        }
    }

    private func publishSnapshot(expectedGeneration: UInt64, forceCommit: Bool) async {
        guard let runtime else { return }
        guard let baseURL = resolvedBaseURL else { return }

        let backgroundTask = BackgroundTaskBox()
        defer { backgroundTask.endIfNeeded() }

        let activeOwner = runtime.resolvedPlaybackAccountID
        let player = runtime.container.player
        let sourceKind: NowPlayingWidgetSourceKind
        let currentSong: LibrarySongItem?

        if activeOwner == nil && forceCommit {
            // Immediately clear account-scoped widget snapshot & cover upon logout;
            // only eligible local tracks may remain if no online session is active.
            if player.hasCurrent, isEligibleForWidget(player.current, activeOwner: nil, player: player) {
                sourceKind = .queue
                currentSong = player.current
            } else if let fallback = resolveFallbackSong(runtime: runtime, activeOwner: nil) {
                sourceKind = fallback.kind
                currentSong = fallback.song
            } else {
                sourceKind = .empty
                currentSong = nil
            }
        } else if player.hasCurrent, isEligibleForWidget(player.current, activeOwner: activeOwner, player: player) {
            sourceKind = .queue
            currentSong = player.current
        } else if let fallback = resolveFallbackSong(runtime: runtime, activeOwner: activeOwner) {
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

        let existingArtworkDir = NowPlayingWidgetStore.artworkDirectoryURL(baseURL: baseURL)
        let prepared = await Self.prepareSnapshot(
            sourceKind: sourceKind,
            current: currentRequest,
            existingArtworkDir: existingArtworkDir
        )

        guard !Task.isCancelled, generation == expectedGeneration else { return }

        let built = prepared.snapshot
        let fingerprint = VisualFingerprint(built)
        if !forceCommit, fingerprint == lastPublishedFingerprint,
           hasPersistedFiles(for: built, baseURL: baseURL) {
            return
        }

        let committed = await diskCommitter.commit(
            generation: expectedGeneration,
            snapshot: built,
            cover: prepared.cover,
            keepFiles: prepared.keepFiles,
            baseURL: baseURL
        )
        guard committed else { return }
        if generation == expectedGeneration {
            lastPublishedFingerprint = fingerprint
        }
        reloadTimelines()
    }

    private func hasPersistedFiles(for snapshot: NowPlayingWidgetSnapshot, baseURL: URL) -> Bool {
        guard let snapURL = NowPlayingWidgetStore.snapshotURL(baseURL: baseURL),
              FileManager.default.fileExists(atPath: snapURL.path) else { return false }
        if let fileName = snapshot.current?.artworkFileName {
            return NowPlayingWidgetStore.artworkFileURL(named: fileName, baseURL: baseURL) != nil
        }
        return true
    }

    private func isEligibleForWidget(_ song: LibrarySongItem, activeOwner: String?, player: NowPlayingModel) -> Bool {
        guard song.unavailabilityReason == nil else { return false }
        guard let owner = song.onlineOwnerID else { return true }
        if let activeOwner, owner == activeOwner { return true }
        return player.canPlayOffline(song)
    }

    @MainActor
    private final class BackgroundTaskBox {
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        init() {
            identifier = UIApplication.shared.beginBackgroundTask(withName: "NowPlayingWidgetSync") { [weak self] in
                Task { @MainActor in self?.endIfNeeded() }
            }
        }

        func endIfNeeded() {
            guard identifier != .invalid else { return }
            let id = identifier
            identifier = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    private func resolveFallbackSong(
        runtime: AppRuntime,
        activeOwner: String?
    ) -> (kind: NowPlayingWidgetSourceKind, song: LibrarySongItem)? {
        let player = runtime.container.player
        if activeOwner != nil,
           let first = runtime.home.cachedDailySongsForWidget.first(where: {
               isEligibleForWidget($0, activeOwner: activeOwner, player: player)
           }) {
            return (.dailyFallback, first)
        }
        if let first = runtime.container.favorites.first(where: {
            isEligibleForWidget($0, activeOwner: activeOwner, player: player)
        }) {
            return (.favoritesFallback, first)
        }
        if let first = runtime.container.allSongs.first(where: {
            isEligibleForWidget($0, activeOwner: activeOwner, player: player)
        }) {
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

    @concurrent private static func prepareSnapshot(
        sourceKind: NowPlayingWidgetSourceKind,
        current: TrackPublishRequest?,
        existingArtworkDir: URL?,
        colors: AlbumArtworkBackdropPreparer = .shared
    ) async -> (
        snapshot: NowPlayingWidgetSnapshot,
        cover: NowPlayingWidgetDiskCommitter.PreparedCover?,
        keepFiles: Set<String>
    ) {
        var keepFiles = Set<String>()
        var builtCurrent: NowPlayingWidgetTrack?
        var preparedCover: NowPlayingWidgetDiskCommitter.PreparedCover?

        if let current, !Task.isCancelled {
            let prepared = await prepareTrackPayload(current, existingArtworkDir: existingArtworkDir, colors: colors)
            builtCurrent = prepared.track
            preparedCover = prepared.cover
            if let name = prepared.track.artworkFileName { keepFiles.insert(name) }
        }

        let snapshot = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion,
            updatedAt: Date(),
            sourceKind: sourceKind,
            current: builtCurrent
        )
        return (snapshot, preparedCover, keepFiles)
    }

    @concurrent private static func prepareTrackPayload(
        _ request: TrackPublishRequest,
        existingArtworkDir: URL?,
        colors: AlbumArtworkBackdropPreparer
    ) async -> (track: NowPlayingWidgetTrack, cover: NowPlayingWidgetDiskCommitter.PreparedCover?) {
        var fileName: String?
        var backdrop = request.backdrop
        var preparedCover: NowPlayingWidgetDiskCommitter.PreparedCover?

        if !Task.isCancelled, existingArtworkDir != nil, let sourceData = loadSourceArtworkData(request) {
            let hash = SHA256.hexDigest(of: sourceData)
            let candidateName = "\(hash.prefix(24))-384.jpg"
            let existingURL = existingArtworkDir?.appending(path: candidateName, directoryHint: .notDirectory)

            if let existingURL, FileManager.default.fileExists(atPath: existingURL.path) {
                fileName = candidateName
                preparedCover = .init(fileName: candidateName, jpegData: nil, sourceData: sourceData)
            } else if let thumbnailData = makeThumbnailJPEG(from: sourceData, maxPixelSize: 384) {
                fileName = candidateName
                preparedCover = .init(fileName: candidateName, jpegData: thumbnailData, sourceData: nil)
            }

            if backdrop == nil, !Task.isCancelled,
               let extracted = try? await colors.preparePrehashed(key: hash, data: sourceData) {
                backdrop = NowPlayingWidgetBackdrop(red: extracted.red, green: extracted.green, blue: extracted.blue)
            }
        }

        let track = NowPlayingWidgetTrack(
            id: request.id,
            title: request.title,
            artist: request.artist,
            artworkFileName: fileName,
            backdrop: backdrop
        )
        return (track, preparedCover)
    }

    @concurrent static func buildTrack(
        _ request: TrackPublishRequest,
        artworkDir: URL?,
        colors: AlbumArtworkBackdropPreparer = .shared
    ) async -> NowPlayingWidgetTrack {
        let prepared = await prepareTrackPayload(request, existingArtworkDir: artworkDir, colors: colors)
        if let artworkDir, let cover = prepared.cover, let jpegData = cover.jpegData {
            let destination = artworkDir.appending(path: cover.fileName, directoryHint: .notDirectory)
            if !FileManager.default.fileExists(atPath: destination.path) {
                do {
                    try jpegData.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    return NowPlayingWidgetTrack(
                        id: prepared.track.id,
                        title: prepared.track.title,
                        artist: prepared.track.artist,
                        artworkFileName: nil,
                        backdrop: prepared.track.backdrop
                    )
                }
            }
        }
        return prepared.track
    }

    private nonisolated static func loadSourceArtworkData(_ request: TrackPublishRequest) -> Data? {
        if let data = request.artworkData, !data.isEmpty { return data }
        if let url = request.artworkFileURL { return try? Data(contentsOf: url) }
        return nil
    }

    nonisolated static func makeThumbnailJPEG(from data: Data, maxPixelSize: Int) -> Data? {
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

extension NowPlayingWidgetCoordinator: PlaybackWidgetStateObserving, HomeWidgetContentObserving {
    func playbackStateDidChangeForWidget() {
        scheduleRefresh(immediate: false)
    }

    func homeContentDidChangeForWidget() {
        scheduleRefresh(immediate: false)
    }
}
