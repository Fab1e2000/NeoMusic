import Network
import Synchronization
import AVFoundation
import UIKit
import XCTest
@testable import NeoMusic
@testable import FrontAMPlayer

extension XCTestCase {
    func autoplayTestDefaults() -> UserDefaults {
        let name = UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }
}

@MainActor enum PlayerTestFixtures {
    @discardableResult nonisolated static func silentAudio(
        at url: URL = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav"),
        seconds: Int = 1
    ) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44100 * seconds)))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].initialize(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    // Write a second at a time so the fixture itself never allocates a full track.
    static func writeLongAudio(at long: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].initialize(repeating: 0, count: Int(buffer.frameLength))
        let file = try AVAudioFile(forWriting: long, settings: format.settings)
        for _ in 0...900 { try file.write(from: buffer) }
    }

    static func owner(tracks: [PlayerTrack]) -> NowPlayingModel {
        NowPlayingModel(queue: tracks.map {
            LibrarySongItem(id: $0.id, title: $0.title, artist: $0.artists, album: $0.albumTitle,
                albumArtist: $0.artists, trackNumber: 1, artwork: .missing, duration: Int($0.duration))
        }, currentIndex: 0, isPlaying: false, elapsed: 0)
    }

    static func state(tracks: [PlayerTrack]) -> PlayerState {
        PlayerState(model: owner(tracks: tracks))
    }

    static func actions() -> PlayerActions {
        PlayerActions(isFavorite: { _ in false }, toggleFavorite: { _ in },
            addToPlaylist: { _ in }, openAlbum: { _ in }, openArtist: { _ in })
    }

    static func library() -> ReferenceLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return ReferenceLibrary(reader: ReferenceLyricsReader(root: root, resolveAudioURL: { _ in nil }))
    }

    nonisolated static func makeOfflineURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    static func artwork() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 60, y: 0, width: 60, height: 120))
        }
    }
}

actor SessionActivation {
    enum RequestError: Error { case missingRequest }
    private var requests: [CheckedContinuation<Bool, Error>?] = []
    var count: Int { requests.count }

    func activate(started: @Sendable () -> Void = {}) async throws -> Bool {
        try await withCheckedThrowingContinuation {
            requests.append($0)
            started()
        }
    }

    func complete(_ index: Int = 0, with result: Result<Bool, Error> = .success(true)) throws {
        guard requests.indices.contains(index), let request = requests[index] else { throw RequestError.missingRequest }
        request.resume(with: result)
        requests[index] = nil
    }
}

@MainActor extension XCTestCase {
    func applicationWindowScene() async throws -> UIWindowScene {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            return scene
        }
        let activation = expectation(forNotification: UIScene.didActivateNotification, object: nil)
        await fulfillment(of: [activation], timeout: 10)
        return try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }
}

final class OfflineTestURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

@MainActor extension XCTestCase {
    func serveAudio(_ file: URL, statusOverride: String? = nil,
                    beforeAudio: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil)
        async throws -> (NWListener, URL) {
        try await serveAudio(file, statusOverride: statusOverride, onFullResponse: nil, beforeAudio: beforeAudio)
    }

    func serveAudio(_ file: URL, statusOverride: String? = nil,
                    onFullResponse: (@Sendable () -> Void)?, beforeAudio: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil)
        async throws -> (NWListener, URL) {
        let audio = try Data(contentsOf: file)
        let queue = DispatchQueue(label: "test.delayed-audio")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        let ready = expectation(description: "Loopback audio server is listening")
        server.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        server.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let headers = String(decoding: data ?? Data(), as: UTF8.self).lowercased()
                let rangeHeader = headers.components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
                let bounds = rangeHeader?.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                let start = bounds?.first.flatMap { Int($0) } ?? 0
                let requestedEnd = bounds.flatMap { $0.count == 2 ? Int($0[1]) : nil }
                let end = min(requestedEnd ?? audio.count - 1, audio.count - 1)
                let partial = rangeHeader != nil && start >= 0 && start <= end
                let probe = partial && start == 0 && end == 1
                let body = partial ? Data(audio[start...end]) : audio
                if body.count == audio.count { onFullResponse?() }
                let status = statusOverride ?? (partial ? "206 Partial Content" : "200 OK")
                let range = partial ? "Content-Range: bytes \(start)-\(end)/\(audio.count)\r\n" : ""
                let header = "HTTP/1.1 \(status)\r\n\(range)Content-Type: audio/wav\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let send: @Sendable () -> Void = {
                    if !probe, headers.hasPrefix("get /slow.wav ") {
                        let prefix = body.count / 8
                        connection.send(content: Data(header.utf8) + body.prefix(prefix), completion: .contentProcessed { _ in
                            queue.asyncAfter(deadline: .now() + 2) {
                                connection.send(content: Data(body.dropFirst(prefix)), completion: .contentProcessed { _ in connection.cancel() })
                            }
                        })
                        return
                    }
                    connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
                if !probe, let beforeAudio { beforeAudio(send) }
                else { queue.asyncAfter(deadline: .now() + (probe ? 0 : 0.25), execute: send) }
            }
        }
        server.start(queue: queue)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(server.port)
        return (server, try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)")))
    }
}

final class NeteaseAccountURLProtocol: URLProtocol, @unchecked Sendable {
    struct State: @unchecked Sendable {
        var body = Data()
        var status = 200
        var error: URLError?
        var headers: [String: String] = [:]
        var sentCookies: [String] = []
        var pending: NeteaseAccountURLProtocol?
        var wait = false
        var started: XCTestExpectation?
        var stopped: XCTestExpectation?
    }
    static let state = Mutex(State())
    private let stopExpectation = Mutex<XCTestExpectation?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let state = Self.state.withLock { state in
            state.sentCookies.append(request.value(forHTTPHeaderField: "Cookie") ?? "")
            if state.wait { state.pending = self }
            return state
        }
        stopExpectation.withLock { $0 = state.stopped }
        state.started?.fulfill()
        guard !state.wait else { return }
        finish(state)
    }

    static func finishPending() {
        let snapshot = state.withLock { state in
            let snapshot = state
            state.pending = nil
            return snapshot
        }
        snapshot.pending?.finish(snapshot)
    }

    private func finish(_ state: State) {
        if let error = state.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: state.status, httpVersion: nil, headerFields: state.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: state.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.state.withLock { if $0.pending === self { $0.pending = nil } }
        let expectation = stopExpectation.withLock { pending in
            defer { pending = nil }
            return pending
        }
        expectation?.fulfill()
    }
}

@MainActor
struct StubManagedDownloadQuery: ManagedDownloadQuerying {
    var isManaged: (LibrarySongItem) -> Bool = { _ in false }
    var fileID: (String) -> String? = { _ in nil }
    var onlineSongID: (String) -> Int64? = { _ in nil }
    var favoriteSongID: (String) -> Int64? = { _ in nil }
    var offline: (String) -> LibrarySongItem? = { _ in nil }
    var history: (String, URL) -> LibrarySongItem? = { _, _ in nil }
    var project: (LibrarySongItem) -> LibrarySongItem = { $0 }

    func isManagedDownloadSong(_ song: LibrarySongItem) -> Bool { isManaged(song) }
    func downloadedFileID(for songID: String) -> String? { fileID(songID) }
    func downloadedOnlineSongID(for songID: String) -> Int64? { onlineSongID(songID) }
    func favoriteDownloadedSongID(for songID: String) -> Int64? { favoriteSongID(songID) }
    func offlineSong(for songID: String) -> LibrarySongItem? { offline(songID) }
    func downloadedHistorySong(for songID: String, playedURL: URL) -> LibrarySongItem? { history(songID, playedURL) }
    func projectLocalSong(_ song: LibrarySongItem) -> LibrarySongItem { project(song) }
}

@MainActor
struct StubSongFavoriteHandler: SongFavoriteHandling {
    var downloaded: (LibrarySongItem, Bool) -> Bool = { _, _ in false }
    var online: (String, Bool) -> Void = { _, _ in }

    func setDownloadedSongFavorite(_ song: LibrarySongItem, isFavorite: Bool) -> Bool { downloaded(song, isFavorite) }
    func setOnlineSongFavorite(id: String, isFavorite: Bool) { online(id, isFavorite) }
}

@MainActor
struct StubPlaylistOnlineService: PlaylistOnlineServing {
    var showsOfflineTracks: Bool = false
    var supportsRetry: Bool = false
    var localTrackLookup: (String) -> LibrarySongItem? = { _ in nil }
    var accountOrderLookup: (String) -> [String]? = { _ in nil }
    var load: (String) async -> Void = { _ in }
    var loadMore: (String) async -> Void = { _ in }
    var complete: (String) async -> Bool = { _ in false }
    var retry: () async -> Void = {}
    var unsubscribe: (String) -> Void = { _ in }

    func localTrack(for songID: String) -> LibrarySongItem? { localTrackLookup(songID) }
    func completeAccountOrder(for playlistID: String) -> [String]? { accountOrderLookup(playlistID) }
    func loadOnlinePlaylist(id: String) async { await load(id) }
    func loadMoreOnlinePlaylist(id: String) async { await loadMore(id) }
    func completeOnlinePlaylist(id: String) async -> Bool { await complete(id) }
    func retryOnline() async { await retry() }
    func unsubscribeOnlinePlaylist(id: String) { unsubscribe(id) }
}

@MainActor
struct StubPlaylistDownloadHandler: PlaylistDownloadHandling {
    var canRemoveDownloadedPlaylist: Bool = false
    var offline: (String) -> LibrarySongItem? = { _ in nil }
    var localRemoved: (String, Set<String>) -> Void = { _, _ in }
    var removeDownloaded: (Int64) -> Void = { _ in }

    func offlineSong(for songID: String) -> LibrarySongItem? { offline(songID) }
    func localTracksRemoved(from playlistID: String, songIDs: Set<String>) { localRemoved(playlistID, songIDs) }
    func removeDownloadedPlaylist(id: Int64) { removeDownloaded(id) }
}

@MainActor
struct StubPlaybackContinuationProvider: PlaybackContinuationProviding {
    var heartAllowed: () -> Bool = { true }
    var offline: () -> Bool = { LibraryNetworkAccess.isOffline }
    var supportsRecommendations: Bool = true
    var owner: (LibrarySongItem) -> String? = { _ in nil }
    var fetch: (@MainActor (AutoplayRequest) async throws -> [LibrarySongItem])?
    var onQueued: () -> Void = {}
    var onUnavailable: () -> Void = {}
    var replenish: (PlaybackQueueContinuation, Bool, Bool) -> Void = { _, _, _ in }

    var canRequestHeartRecommendations: Bool { heartAllowed() }
    var isRecommendationsOffline: Bool { offline() }

    func recommendationOwner(for song: LibrarySongItem) -> String? { owner(song) }
    func fetchRecommendations(for request: AutoplayRequest) async throws -> [LibrarySongItem] {
        guard let fetch else { return [] }
        return try await fetch(request)
    }
    func didQueueRecommendations() { onQueued() }
    func recommendationsUnavailable() { onUnavailable() }
    func replenishQueue(continuation: PlaybackQueueContinuation, shouldAdvance: Bool, playbackEnded: Bool) {
        replenish(continuation, shouldAdvance, playbackEnded)
    }
}

@MainActor
struct StubPlaybackReportingObserver: PlaybackReportingObserving {
    var onCollectionStarted: (PlaybackCollectionReference) -> Void = { _ in }
    var onConfirmed: (LibrarySongItem, PlaybackCollectionReference?) -> Void = { _, _ in }
    var onFinished: (NowPlayingModel.PlaybackReportingEvent) -> Void = { _ in }
    var onDraftChanged: (NowPlayingModel.PlaybackReportingEvent?) -> Void = { _ in }

    func playbackDidStartCollection(_ collection: PlaybackCollectionReference) { onCollectionStarted(collection) }
    func playbackDidConfirm(song: LibrarySongItem, collection: PlaybackCollectionReference?) { onConfirmed(song, collection) }
    func playbackDidFinish(_ event: NowPlayingModel.PlaybackReportingEvent) { onFinished(event) }
    func playbackReportingDraftDidChange(_ event: NowPlayingModel.PlaybackReportingEvent?) { onDraftChanged(event) }
}

@MainActor
struct StubPlaybackFavoriteService: PlaybackFavoriteServing {
    var supportsFavoriteToggle: Bool = true
    var resolve: (LibrarySongItem) -> Bool? = { $0.isFavorite }
    var toggle: (LibrarySongItem) -> Void = { _ in }
    var retainSaved: (LibrarySongItem) -> Bool = { _ in false }

    func resolveFavoriteState(for song: LibrarySongItem) -> Bool? { resolve(song) }
    func toggleFavorite(for song: LibrarySongItem) { toggle(song) }
    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool { retainSaved(song) }
}

@MainActor
struct StubPlaybackSingAlongPresenter: PlaybackSingAlongPresenting {
    var onSync: (Bool, Double) -> Void = { _, _ in }
    var onAvailabilityChanged: () -> Void = {}
    var onFailure: (String) -> Void = { _ in }

    func syncSingAlongState(isEnabled: Bool, vocalLevel: Double) { onSync(isEnabled, vocalLevel) }
    func notifySingAlongAvailabilityChanged() { onAvailabilityChanged() }
    func showSingAlongFailureMessage(_ message: String) { onFailure(message) }
}

@MainActor
final class StubWidgetStateObserver: PlaybackWidgetStateObserving {
    let onChange: () -> Void
    init(_ onChange: @escaping () -> Void) { self.onChange = onChange }
    func playbackStateDidChangeForWidget() { onChange() }
}

@MainActor
final class StubDownloadLoginPresenter: DownloadLoginPresenting {
    let onLogin: () -> Void
    init(_ onLogin: @escaping () -> Void) { self.onLogin = onLogin }
    func requestLoginForDownloadAction() { onLogin() }
}

@MainActor
final class StubLocalLibraryRuntimeObserver: LocalLibraryRuntimeObserving {
    var onRestored: () -> Void
    var onPublished: () -> Void
    init(onRestored: @escaping () -> Void = {}, onPublished: @escaping () -> Void = {}) {
        self.onRestored = onRestored
        self.onPublished = onPublished
    }
    func localLibraryDidRestoreState() { onRestored() }
    func localLibraryDidPublishLocalSongs() { onPublished() }
}

@MainActor
struct StubDownloadSongPreparer: DownloadSongPreparing {
    var resolveQueue: (LibrarySongItem) -> LibrarySongItem? = { $0 }
    var prepareAction: (LibrarySongItem) -> LibrarySongItem? = { $0 }

    func resolveQueueDownload(for song: LibrarySongItem) -> LibrarySongItem? { resolveQueue(song) }
    func prepareSongForLibraryAction(_ song: LibrarySongItem) -> LibrarySongItem? { prepareAction(song) }
}

@MainActor
struct StubAccountSongServices: AccountSongServices {
    var favorite: (LibrarySongItem) -> OnlineSongFavorite? = { _ in nil }
    var retainSaved: (LibrarySongItem) -> Bool = { _ in false }

    func favoriteForAccountSong(_ song: LibrarySongItem) -> OnlineSongFavorite? { favorite(song) }
    func shouldRetainSavedFavorite(for song: LibrarySongItem) -> Bool { retainSaved(song) }
}

@MainActor
struct StubSimilarSongPlayer: SimilarSongPlaying {
    var play: (LibrarySongItem) -> Void = { _ in }
    var supports: (LibrarySongItem) -> Bool = { _ in false }

    func playSimilarSongs(for song: LibrarySongItem) { play(song) }
    func supportsSimilarSongs(for song: LibrarySongItem) -> Bool { supports(song) }
}

@MainActor
struct StubRemotePlaybackResourceProvider: RemotePlaybackResourceProviding {
    var supportsSingAlong: Bool = false
    var offline: (String) -> PlaybackResource? = { _ in nil }
    var online: (String) async throws -> PlaybackResource = { _ in throw URLError(.userAuthenticationRequired) }
    var probeSingAlong: (String) async -> Bool? = { _ in nil }
    var resolveSingAlong: (String, Float) async throws -> PlaybackResource? = { _, _ in nil }

    func resolveOfflineResource(for songID: String) -> PlaybackResource? { offline(songID) }
    func resolveOnlineResource(for songID: String) async throws -> PlaybackResource { try await online(songID) }
    func probeSingAlongAvailability(for songID: String) async -> Bool? { await probeSingAlong(songID) }
    func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
        try await resolveSingAlong(songID, initialVocalLevel)
    }
}
