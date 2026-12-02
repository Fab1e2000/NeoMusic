import XCTest
import Synchronization
@testable import NeoMusic

@MainActor final class ArtistFrontendActionTests: XCTestCase {
    private struct Subscriptions: Encodable {
        let artists: [NeteaseArtistReference] = []
        let albums: [NeteaseArtistAlbum] = []
        let refreshedAt: [String: Date] = [:]
    }

    private func fixture(offline: Bool = false, container: AppContainer = .shared) async throws -> (ArtistMusicIntegration, NeteaseArtistStore, URL) {
        ArtistFrontendProtocol.state.withLock { $0 = .init(offline: offline) }
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        try await cache.save(Subscriptions(), scope: "42", key: "subscriptions")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtistFrontendProtocol.self]
        let store = NeteaseArtistStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(
            session: URLSession(configuration: configuration))), directory: directory)
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil),
                                       credential: try .init(musicU: "fixture"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, artists: store)
        await account.restoreCachedContent()
        if let current = LocalLibrary.toasts.current { LocalLibrary.toasts.dismiss(current) }
        return (ArtistMusicIntegration(account: account, container: container), store, directory)
    }

    func testOfflineCollectionActionsUseDownloadedTracksAndRejectMissingCollectionsBeforeLoading() async throws {
        let container = AppContainer()
        let (integration, store, directory) = try await fixture(container: container)
        defer { try? FileManager.default.removeItem(at: directory) }
        let song = LibrarySongItem(id: "Downloads/one.flac", title: "Song", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing, onlineAlbumID: 8,
                                   artistReferences: [.init(id: "catalog:artist:7", name: "Artist")])
        container.songLibrary.replace([song])
        let actions = integration.collectionActions
        var denied = 0
        var feedback: [LibraryHaptics.Feedback] = []
        let previousPaths = ArtistFrontendProtocol.state.withLock { $0.paths }
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denied += 1 })) {
            LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                actions.playNext(.album("catalog:album:8"))
                actions.playLater(.artist("catalog:artist:7"))
                actions.addToPlaylist(.album("catalog:album:8"))
                XCTAssertEqual(container.player.queue.map(\.id), [song.id, song.id])
                XCTAssertEqual(container.playlistLibrary.pendingAddition?.songs.map(\.id), [song.id])
                container.playlistLibrary.pendingAddition = nil
                actions.playNext(.artist("catalog:artist:90"))
                actions.playLater(.album("catalog:album:90"))
                actions.addToPlaylist(.artist("catalog:artist:90"))
                XCTAssertNil(container.playlistLibrary.pendingAddition)
                XCTAssertEqual(container.player.queue.count, 2)
                XCTAssertEqual(denied, 3)
                XCTAssertEqual(feedback, [.impact, .impact])
            }
        }
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.paths }, previousPaths)
        await store.invalidate()
    }

    func testOnlineCollectionLoadFailurePublishesOneErrorAndLeavesQueueEmpty() async throws {
        let container = AppContainer()
        let (integration, store, directory) = try await fixture(offline: true, container: container)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pulse = expectation(description: "Failed album load publishes an error")
        var feedback: [LibraryHaptics.Feedback] = []
        await LibraryHaptics.$output.withValue(.init { feedback.append($0); if $0 == .error { pulse.fulfill() } }) {
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
                integration.collectionActions.playNext(.album("catalog:album:8"))
            }
            await fulfillment(of: [pulse], timeout: 2)
        }
        guard case .error = container.toasts.current?.toast else { return XCTFail("Missing load error") }
        XCTAssertEqual(feedback, [.error])
        XCTAssertTrue(container.player.queue.isEmpty)
        XCTAssertNil(container.playlistLibrary.pendingAddition)
        await store.invalidate()
    }

    func testArtistEntryUsesOnlyTheCurrentArtworksTheme() {
        let current = Artwork.file(URL(fileURLWithPath: "/current.png"))
        let previous = Artwork.file(URL(fileURLWithPath: "/previous.png"))
        let theme = ArtistBackdropColor(red: 0.14, green: 0.03, blue: 0.03)
        guard case .loading = ArtistPageBackground(artwork: current, result: (previous, theme)),
              case .loading = ArtistPageBackground(artwork: .deferred(id: "artist", placeholder: .missing), result: nil),
              case .ready = ArtistPageBackground(artwork: current, result: (current, theme)),
              case .unavailable = ArtistPageBackground(artwork: current, result: (current, nil)),
              case .unavailable = ArtistPageBackground(artwork: .missing, result: nil) else {
            return XCTFail("Pending artwork, a matching theme, and confirmed failure require different backgrounds")
        }
    }

    func testAddingReleaseTwiceDoesNotToggleSubscriptionOff() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let route = LibraryRoute.album("catalog:album:8")
        await integration.setSubscribed(route, subscribed: true)?.value
        XCTAssertEqual(store.subscribedAlbums.map(\.id), [8])
        await integration.setSubscribed(route, subscribed: true)?.value
        XCTAssertEqual(store.subscribedAlbums.map(\.id), [8])
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.writes }, 1)
        XCTAssertNil(LocalLibrary.toasts.current, "Album collection uses its confirmed button state")
        await store.invalidate()
    }

    func testArtistSuccessFeedbackFollowsConfirmedSubscription() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        await integration.setSubscribed(.artist("catalog:artist:7"), subscribed: true)?.value
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        let presentation = try XCTUnwrap(LocalLibrary.toasts.current)
        XCTAssertEqual(presentation.toast.title, "已喜爱")
        LocalLibrary.toasts.dismiss(presentation)
        await store.invalidate()
    }

    func testArtistUnsubscribeIsConfirmedByTheAccountList() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let route = LibraryRoute.artist("catalog:artist:7")
        await integration.setSubscribed(route, subscribed: true)?.value
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        await integration.setSubscribed(route, subscribed: false)?.value
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.paths }, [
            "/weapi/artist/sub", "/eapi/artist/sublist", "/weapi/artist/unsub", "/eapi/artist/sublist"
        ])
        if let notice = LocalLibrary.toasts.current { LocalLibrary.toasts.dismiss(notice) }
        await store.invalidate()
    }

    func testArtistWriteRejectionDoesNotPublishSuccess() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        ArtistFrontendProtocol.state.withLock { $0.rejectArtistWrite = true }
        await integration.setSubscribed(.artist("catalog:artist:7"), subscribed: true)?.value
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.paths }, ["/weapi/artist/sub", "/eapi/artist/sublist"])
        let presentation = try XCTUnwrap(LocalLibrary.toasts.current)
        guard case .error = presentation.toast else { return XCTFail("Server rejection must remain an error") }
        LocalLibrary.toasts.dismiss(presentation)
        await store.invalidate()
    }

    func testArtistDetailRetryUsesOnlyItsFailedRead() async throws {
        let container = AppContainer()
        let (integration, store, directory) = try await fixture(container: container)
        defer { try? FileManager.default.removeItem(at: directory) }
        integration.connect()
        let route = LibraryRoute.artist("catalog:artist:7")
        ArtistFrontendProtocol.state.withLock {
            $0.rejectArtistWrite = true
            $0.rejectBiography = true
        }
        await integration.load(route)
        await integration.setSubscribed(route, subscribed: true)?.value
        XCTAssertNotNil(store.errors["write:true:7"])
        XCTAssertEqual(integration.artistDetail(7)?.errors.keys.sorted(), ["biography:7"])
        XCTAssertEqual(integration.artistDetail(7)?.latestCaption,
                       ArtistMusicIntegration.albumReleaseDateText(Date(timeIntervalSince1970: 1_609_430_400)))

        ArtistFrontendProtocol.state.withLock {
            $0.paths.removeAll()
            $0.rejectBiography = false
        }
        await integration.retryArtistDetail(route, key: "write:true:7")
        await integration.retryArtistDetail(route, key: "biography:7")
        let paths = ArtistFrontendProtocol.state.withLock { $0.paths }
        XCTAssertEqual(paths.count, 1)
        XCTAssertTrue(paths.first?.hasSuffix("/artist/introduction") == true)
        XCTAssertEqual(integration.artistDetail(7)?.biography, "Artist biography")
        XCTAssertTrue(integration.artistDetail(7)?.errors.isEmpty == true)
        await store.invalidate()
    }

    func testArtistFailureDoesNotPublishSuccess() async throws {
        let (integration, store, directory) = try await fixture(offline: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        await integration.setSubscribed(.artist("catalog:artist:7"), subscribed: true)?.value
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        let presentation = try XCTUnwrap(LocalLibrary.toasts.current)
        guard case .error = presentation.toast else { return XCTFail("Failure must remain an error") }
        LocalLibrary.toasts.dismiss(presentation)
        await store.invalidate()
    }

    func testUnreadyStoreDoesNotPublishSuccessfulFeedback() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        await store.invalidate()
        await integration.setSubscribed(.artist("catalog:artist:7"), subscribed: true)?.value
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.writes }, 0)
        let presentation = try XCTUnwrap(LocalLibrary.toasts.current)
        guard case .error = presentation.toast else { return XCTFail("Unready content must not report success") }
        LocalLibrary.toasts.dismiss(presentation)
    }

    func testReleaseFromOtherOwnerAndCancelledActionDoNotWrite() async throws {
        let (integration, store, directory) = try await fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var item = LibraryShelfItem(id: "catalog:album:8", title: "Album", artwork: .missing,
            route: .album("catalog:album:8"), sourceOwnerID: "43")
        XCTAssertNil(integration.collectRelease(item))
        item.sourceOwnerID = "42"
        let task = try XCTUnwrap(integration.collectRelease(item))
        task.cancel()
        await task.value
        XCTAssertEqual(ArtistFrontendProtocol.state.withLock { $0.writes }, 0)
        XCTAssertNil(LocalLibrary.toasts.current)
        await store.invalidate()
    }
}

private final class ArtistFrontendProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var offline = false
        var writes = 0
        var artistSubscribed = false
        var rejectArtistWrite = false
        var rejectBiography = false
        var paths: [String] = []
    }
    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        let (offline, artistSubscribed, reject, rejectBiography) = Self.state.withLock { state in
            state.paths.append(path)
            if path.hasSuffix("/sub") { state.writes += 1 }
            if !state.offline && !state.rejectArtistWrite {
                if path == "/weapi/artist/sub" { state.artistSubscribed = true }
                if path == "/weapi/artist/unsub" { state.artistSubscribed = false }
            }
            return (state.offline, state.artistSubscribed, state.rejectArtistWrite, state.rejectBiography)
        }
        if offline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let body: String
        if reject && (path == "/weapi/artist/sub" || path == "/weapi/artist/unsub") {
            body = #"{"code":-460,"message":"检测到网络环境存在风险"}"#
        } else if path.contains("artist/sublist") {
            body = artistSubscribed ? #"{"code":200,"data":[{"id":7,"name":"Artist"}],"hasMore":false}"#
                : #"{"code":200,"data":[],"hasMore":false}"#
        } else if path.contains("album/sublist") {
            body = #"{"code":200,"data":[{"id":8,"name":"Album","artists":[{"id":7,"name":"Artist"}],"size":10}],"hasMore":false}"#
        } else if path.hasSuffix("/v1/artist/7") {
            body = #"{"code":200,"artist":{"id":7,"name":"Artist"},"hotSongs":[]}"#
        } else if path.hasSuffix("/artist/introduction") {
            body = rejectBiography ? #"{"code":500}"# : #"{"code":200,"briefDesc":"Artist biography"}"#
        } else if path.hasSuffix("/artist/albums/7") {
            body = #"{"code":200,"hotAlbums":[{"id":8,"name":"Album","publishTime":1609430400000,"type":"Album","size":10}],"more":false}"#
        } else if path.hasSuffix("/discovery/simiArtist") {
            body = #"{"code":200,"artists":[]}"#
        } else {
            body = #"{"code":200}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
