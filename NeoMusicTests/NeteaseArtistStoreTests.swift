import XCTest
import Observation
import Synchronization
import UIKit
@testable import NeoMusic

@MainActor final class NeteaseArtistStoreTests: XCTestCase {
    private func store(offline: Bool = false) async throws -> NeteaseArtistStore {
        ArtistStoreProtocol.state.withLock { $0 = (offline, 0, []) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtistStoreProtocol.self]
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: URLSession(configuration: configuration)))
        let store = NeteaseArtistStore(client: client, directory: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        await store.activate(.init(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test")), refresh: false)
        return store
    }
    func testStaleArtistAndAlbumReadsPreserveConfirmedMembershipAndCache() async throws {
        let artistPath = "/eapi/artist/sublist", albumPath = "/eapi/album/sublist"
        let stale = expectation(description: "Both refresh reads are waiting")
        stale.expectedFulfillmentCount = 2
        let (network, directory, saved) = try subscriptionRaceFixture(paths: [artistPath, albumPath], started: stale)
        defer { network.invalidateAndCancel(); try? FileManager.default.removeItem(at: directory) }
        let client = NeteaseMusicClient(transport: .init(session: network))
        let store = NeteaseArtistStore(client: client, directory: directory)
        await store.activate(saved, refresh: false)
        let refresh = Task { await store.refresh(force: true) }
        await fulfillment(of: [stale], timeout: 3)

        try await store.setArtistSubscribed(id: 7, subscribed: true)
        try await store.setAlbumSubscribed(id: 8, subscribed: true)
        let date = try XCTUnwrap(store.albumAddedDate(8))
        SubscriptionRaceProtocol.release(artistPath, body: #"{"code":200,"data":[{"id":9,"name":"Other artist"}],"hasMore":false}"#)
        SubscriptionRaceProtocol.release(albumPath, body: #"{"code":200,"data":[{"id":10,"name":"Other album"}],"hasMore":false}"#)
        await refresh.value

        XCTAssertEqual(Set(store.subscribedArtists.map(\.id)), [7, 9])
        XCTAssertEqual(Set(store.subscribedAlbums.map(\.id)), [8, 10])
        XCTAssertEqual(store.albumAddedDate(8), date)
        await store.waitForCacheWrites()
        let restored = NeteaseArtistStore(client: client, directory: directory)
        await restored.activate(saved, refresh: false)
        XCTAssertEqual(Set(restored.subscribedArtists.map(\.id)), [7, 9])
        XCTAssertEqual(Set(restored.subscribedAlbums.map(\.id)), [8, 10])
        XCTAssertEqual(restored.albumAddedDate(8), date)
    }

    func testStalePlaylistRefreshCannotUndoConfirmedSubscriptionOrOverwriteCache() async throws {
        let listPath = "/eapi/user/playlist"
        let stale = expectation(description: "Playlist refresh read is waiting")
        let (network, directory, saved) = try subscriptionRaceFixture(paths: [listPath], started: stale)
        defer { network.invalidateAndCancel(); try? FileManager.default.removeItem(at: directory) }
        let client = NeteaseMusicClient(transport: .init(session: network))
        let store = NeteaseMusicStore(client: client, directory: directory)
        await store.activate(saved, refresh: false)
        let refresh = Task { await store.refresh(force: true) }
        await fulfillment(of: [stale], timeout: 3)

        try await store.setPlaylistSubscribed(id: 11, subscribed: true)
        XCTAssertEqual(store.playlists.map(\.id), [11])
        SubscriptionRaceProtocol.release(listPath, body: #"{"code":200,"playlist":[],"more":false}"#)
        await refresh.value
        XCTAssertEqual(store.playlists.map(\.id), [11])
        await store.waitForCacheWrites()
        let restored = NeteaseMusicStore(client: client, directory: directory)
        await restored.activate(saved, refresh: false)
        XCTAssertEqual(restored.playlists.map(\.id), [11])
        XCTAssertEqual(restored.playlists.first?.isSubscribed, true)
    }

    private func subscriptionRaceFixture(paths: Set<String>, started: XCTestExpectation) throws -> (URLSession, URL, NeteaseSavedSession) {
        SubscriptionRaceProtocol.state.withLock { state in
            state = .init(blockFirst: paths, onBlocked: { started.fulfill() })
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SubscriptionRaceProtocol.self]
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Fixture", avatarURL: nil),
                                        credential: try .init(musicU: "fixture"))
        return (URLSession(configuration: configuration), directory, saved)
    }

    func testSuccessfulWriteWithMismatchingReadbackFails() async throws {
        let store = try await store()
        do { try await store.setArtistSubscribed(id: 7, subscribed: true); XCTFail("Mismatching state accepted") }
        catch { XCTAssertFalse(store.subscribedArtists.contains { $0.id == 7 }) }
        XCTAssertEqual(ArtistStoreProtocol.state.withLock { $0.1 }, 2)
    }
    func testOfflineWriteDoesNotReadBackOrRetry() async throws {
        let store = try await store(offline: true)
        do { try await store.setArtistSubscribed(id: 7, subscribed: true); XCTFail("Offline write accepted") }
        catch { XCTAssertTrue(store.subscribedArtists.isEmpty) }
        let paths = ArtistStoreProtocol.state.withLock { $0.2 }
        XCTAssertEqual(Set(paths), ["/weapi/artist/sub"], "Offline writes must not trigger a read-back request: \(paths)")
        await store.invalidate()
    }
    func testInvalidationClearsAndSuppressesPendingLoad() async throws {
        let store = try await store()
        let task = Task { await store.loadArtist(id: 7) }
        await Task.yield()
        await store.invalidate()
        await task.value
        XCTAssertNil(store.userID)
        XCTAssertTrue(store.details.isEmpty)
        XCTAssertTrue(store.releases.isEmpty)
        XCTAssertTrue(store.errors.isEmpty)
    }
    func testAccountCacheIsolationAndGuestRestoration() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        struct SubscriptionsFixture: Encodable {
            let artists: [NeteaseArtistReference]
            let albums: [NeteaseArtistAlbum]
            let refreshedAt: [String: Date]
        }
        try await NeteasePageCache(directory: root.appendingPathComponent("Pages"))
            .save(SubscriptionsFixture(artists: [.init(id: 7, name: "Public", artworkURL: nil)], albums: [], refreshedAt: [:]),
                  scope: "public", key: "subscriptions")
        let store = NeteaseArtistStore(directory: root)
        await store.activate(nil, refresh: false)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        await store.invalidate()
        XCTAssertTrue(store.subscribedArtists.isEmpty)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        await store.activate(nil, refresh: false)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
    }
    func testRestoringSubscribedArtistsDoesNotDownloadMissingArtwork() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = try XCTUnwrap(URL(string: "https://artwork.test/subscribed.png"))
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        try await cache.save(ArtistSubscriptionsFixture(artists: [.init(id: 7, name: "Artist", artworkURL: remote)],
            albums: [], refreshedAt: [:]), scope: "42", key: "subscriptions")
        let store = try await contentStore(directory: directory)
        let request = expectation(description: "Cache restoration must not issue an artwork request")
        request.isInverted = true
        let data = try portraitPNG()
        ArtistContentProtocol.state.withLock {
            $0.artworkData = data
            $0.onArtworkRequest = { request.fulfill() }
        }
        let session = NeteaseSavedSession(profile: .init(userID: 42, nickname: "User", avatarURL: nil),
                                          credential: try .init(musicU: "test"))
        await store.activate(session, refresh: false)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        await fulfillment(of: [request], timeout: 0.3)
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty })
        await store.invalidate()
    }

    func testGuestCannotWriteSubscriptions() async {
        let store = NeteaseArtistStore(directory: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        do {
            try await store.setArtistSubscribed(id: 7, subscribed: true)
            XCTFail("Guest write succeeded")
        } catch {
            XCTAssertEqual(error as? NeteaseAccountError, .authenticationRequired)
        }
        XCTAssertTrue(store.subscribedArtists.isEmpty)
    }
    private func contentStore(directory: URL? = nil, userID: Int64? = nil) async throws -> NeteaseArtistStore {
        ArtistContentProtocol.state.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtistContentProtocol.self]
        let session = URLSession(configuration: configuration)
        let store = NeteaseArtistStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: session)),
                                      directory: directory ?? URL.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                      artworkSession: session)
        let saved = try userID.map { NeteaseSavedSession(profile: .init(userID: $0, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test")) }
        await store.activate(saved, refresh: false)
        return store
    }

    func testArtistPlaybackLoadRequestsOnlySongsAndPublishesOnce() async throws {
        let store = try await contentStore()
        var publications = 0
        store.onChange = { publications += 1 }
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(store.details[7]?.songs.map(\.id), [70])
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/eapi/v1/artist/7"])
        XCTAssertEqual(publications, 1)
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths.count }, 1)
        XCTAssertEqual(publications, 1)
        await store.loadArtistSongs(id: 7, force: true)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths.count }, 2)
        XCTAssertEqual(publications, 1, "Identical network content keeps the existing page")
        await store.invalidate()
    }

    func testOverlappingArtistSongLoadsShareOneRequest() async throws {
        let store = try await contentStore()
        async let first: Void = store.loadArtistSongs(id: 7)
        async let second: Void = store.loadArtistSongs(id: 7)
        _ = await (first, second)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/eapi/v1/artist/7"])
        XCTAssertEqual(store.cachedSongs.map(\.id), [70])
        await store.invalidate()
    }

    func testLibraryPortraitDemandDeduplicatesAndPublishesAfterArtworkArrives() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await contentStore(directory: directory, userID: 42)
        let remote = try XCTUnwrap(URL(string: "https://artwork.test/portrait.png"))
        let requested = expectation(description: "Portrait image requested")
        ArtistContentProtocol.state.withLock {
            $0.portraitURL = remote
            $0.onArtworkRequest = { requested.fulfill() }
        }
        let first = Task { await store.prepareLibraryPortrait(7) }
        let second = Task { await store.prepareLibraryPortrait(7) }
        await fulfillment(of: [requested], timeout: 3)
        XCTAssertNil(store.libraryPortraitFile(7))
        XCTAssertTrue(store.details.isEmpty)
        let changes = Mutex(0)
        withObservationTracking { _ = store.libraryPortraitFile(7) } onChange: { changes.withLock { $0 += 1 } }
        ArtistContentProtocol.finishArtwork(try portraitPNG())
        await first.value
        await second.value
        XCTAssertEqual(changes.withLock { $0 }, 1)
        let file = try XCTUnwrap(store.libraryPortraitFile(7))
        XCTAssertEqual(file, store.cachedArtworkURL(remote))
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/eapi/artist/head/info/get", "/portrait.png"])

        let credential = try NeteaseCredential(musicU: "test")
        await store.activate(.init(profile: .init(userID: 43, nickname: "Other", avatarURL: nil),
                                   credential: credential), refresh: false)
        XCTAssertNil(store.libraryPortraitFile(7))
        let wrongOwner = await store.restoreCachedLibraryPortrait(7, session: store.sessionRevision)
        XCTAssertNil(wrongOwner)
        await store.activate(.init(profile: .init(userID: 42, nickname: "Test", avatarURL: nil),
                                   credential: credential), refresh: false)
        let restored = await store.restoreCachedLibraryPortrait(7, session: store.sessionRevision)
        XCTAssertEqual(restored, file)
        await store.prepareLibraryPortrait(7)
        XCTAssertEqual(store.libraryPortraitFile(7), file)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths.count }, 2)
        await store.invalidate()
    }

    func testLibraryPortraitAfterPrefetchWindowUsesSubscribedURL() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let remote = try XCTUnwrap(URL(string: "https://artwork.test/subscribed.png"))
        var artists = (1...6).map { NeteaseArtistReference(id: Int64($0), name: "Artist \($0)", artworkURL: nil) }
        artists.append(.init(id: 7, name: "Subscribed", artworkURL: remote))
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        try await cache.save(ArtistSubscriptionsFixture(artists: artists, albums: [], refreshedAt: [:]),
                             scope: "42", key: "subscriptions")
        let store = try await contentStore(directory: directory, userID: 42)
        let png = try portraitPNG()
        ArtistContentProtocol.state.withLock { $0.artworkData = png }
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, [])
        await store.prepareLibraryPortrait(7)
        XCTAssertNotNil(store.libraryPortraitFile(7))
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/subscribed.png"])
        XCTAssertTrue(store.details.isEmpty)
        await store.invalidate()
    }

    func testInvalidationCancelsOutstandingLibraryPortrait() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await contentStore(directory: directory, userID: 42)
        let remote = try XCTUnwrap(URL(string: "https://artwork.test/pending.png"))
        let requested = expectation(description: "Old session portrait requested")
        ArtistContentProtocol.state.withLock {
            $0.portraitURL = remote
            $0.onArtworkRequest = { requested.fulfill() }
        }
        let pending = Task { await store.prepareLibraryPortrait(7) }
        await fulfillment(of: [requested], timeout: 3)
        await store.invalidate()
        await pending.value
        ArtistContentProtocol.finishArtwork(try portraitPNG())
        XCTAssertNil(store.libraryPortraitFile(7))
        let session = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil),
                                          credential: try .init(musicU: "test"))
        await store.activate(session, refresh: false)
        let staleFile = await store.cachedArtworkFile(remote)
        XCTAssertNil(staleFile)
        await store.invalidate()
    }

    private func portraitPNG() throws -> Data {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return try XCTUnwrap(image.pngData())
    }

    func testFullArtistLoadPublishesEachResourceAtMostOnce() async throws {
        let store = try await contentStore()
        var publications = 0
        store.onChange = { publications += 1 }
        await store.loadArtist(id: 7)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths.count }, 4)
        XCTAssertEqual(store.details[7]?.biography, "Full biography")
        XCTAssertLessThanOrEqual(publications, 4)
        XCTAssertGreaterThanOrEqual(publications, 3)
        await store.invalidate()
    }

    func testUnrelatedArtistLoadDoesNotInvalidatePresentedArtist() async throws {
        let store = try await contentStore()
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
                                    validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
                                    cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, artists: store)
        let integration = ArtistMusicIntegration(account: account)
        integration.connect()
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(integration.artistDetail(7)?.name, "Artist 7")
        let changes = Mutex(0)
        withObservationTracking { _ = integration.artistDetail(7) } onChange: { changes.withLock { $0 += 1 } }
        await store.loadArtistSongs(id: 8)
        XCTAssertEqual(changes.withLock { $0 }, 0)
        XCTAssertEqual(integration.artistDetail(8)?.songs.map(\.title), ["Song 80"])
        await store.invalidate()
    }

    func testRemovedArtistSongsLeaveThePublishedCatalog() async throws {
        let store = try await contentStore(userID: 42)
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
                                    validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil },
                                    loadAvatar: { _ in Data() }, clearAvatarCache: {}, artists: store)
        await account.restoreCachedContent()
        let integration = ArtistMusicIntegration(account: account)
        integration.connect()
        await store.loadArtistSongs(id: 7)
        XCTAssertNotNil(LocalLibrary.songLibrary.song(id: "netease:42:70"))
        ArtistContentProtocol.state.withLock { $0.emptySongs = true }
        await store.loadArtistSongs(id: 7, force: true)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertNil(LocalLibrary.songLibrary.song(id: "netease:42:70"))
        XCTAssertEqual(integration.artistDetail(7)?.songs.count, 0)
        await store.invalidate()
    }

    func testRemovedArtistSongsKeepLateArtworkForCurrentQueueAndLocalPlaylistOnly() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await contentStore(directory: directory, userID: 42)
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, artists: store)
        await account.restoreCachedContent()
        let remote = try XCTUnwrap(URL(string: "https://artwork.test/\(UUID().uuidString).png"))
        ArtistContentProtocol.state.withLock { $0.artworkURL = remote }
        let sentinel = LibrarySongItem(id: "local-sentinel", title: "Local", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let player = NowPlayingModel(queue: [sentinel], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        player.restoreOnlineIdentity(ownerID: "42")
        let library = PlaylistLibrary(playlists: [])
        library.restoreOnlineIdentity(ownerID: "42")
        let playlist = try XCTUnwrap(library.createPlaylist(named: "Retained songs", artwork: .playlist, in: nil))
        let integration = ArtistMusicIntegration(account: account, player: player, playlistLibrary: library)
        integration.connect()
        let artistIDs: [Int64] = [7, 8, 9, 10]
        for id in artistIDs { await store.loadArtistSongs(id: id) }
        var inspected: [Int] = []
        integration.onInspectOrphanCandidates = { inspected.append($0) }
        store.onArtworkChange?([remote])
        XCTAssertEqual(inspected, [0], "Songs still owned by detail routes need no orphan check")
        let queued = try XCTUnwrap(LocalLibrary.songLibrary.song(id: "netease:42:70"))
        let savedSong = try XCTUnwrap(LocalLibrary.songLibrary.song(id: "netease:42:80"))
        let otherOwner = LibrarySongItem(id: "netease:43:100", title: "Other owner", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        player.appendLater([queued, otherOwner])
        XCTAssertEqual(library.addSongs([savedSong], to: playlist.id), 1)
        ArtistContentProtocol.state.withLock { $0.emptySongs = true }
        for id in artistIDs { await store.loadArtistSongs(id: id, force: true) }
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertNotNil(LocalLibrary.songLibrary.song(id: queued.id))
        XCTAssertNotNil(LocalLibrary.songLibrary.song(id: savedSong.id))
        XCTAssertNil(LocalLibrary.songLibrary.song(id: "netease:42:90"))
        XCTAssertNil(LocalLibrary.songLibrary.song(id: "netease:42:100"), "Another account's reference must not retain this session's metadata")

        let imageReady = expectation(description: "Late artist artwork reaches retained songs")
        let publishArtwork = store.onArtworkChange
        store.onArtworkChange = { urls in
            publishArtwork?(urls)
            if urls.contains(remote) { imageReady.fulfill() }
        }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        ArtistContentProtocol.finishArtwork(try XCTUnwrap(image.pngData()))
        await fulfillment(of: [imageReady], timeout: 3)
        store.onArtworkChange = publishArtwork
        let file = try XCTUnwrap(store.cachedArtworkURL(remote))
        XCTAssertEqual(player.queue.first { $0.id == queued.id }?.artworkURL, file)
        XCTAssertEqual(library.songs(in: playlist.id).first?.artworkURL, file)
        XCTAssertNil(player.queue.first { $0.id == otherOwner.id }?.artworkURL)

        player.removeQueueEntry(at: try XCTUnwrap(player.queue.firstIndex { $0.id == queued.id }))
        library.removeSong(savedSong.id, from: playlist.id)
        inspected = []
        store.onArtworkChange?([remote])
        XCTAssertEqual(inspected, [2], "Only the previously retained queue and playlist songs need a new check")
        XCTAssertNil(LocalLibrary.songLibrary.song(id: queued.id), "Unused retained metadata leaves on the next publication")
        XCTAssertNil(LocalLibrary.songLibrary.song(id: savedSong.id))
        await store.invalidate()
        let afterInvalidation = player.queue
        publishArtwork?([remote])
        XCTAssertEqual(player.queue, afterInvalidation, "A late callback from the invalidated session must not publish")
    }

    func testArtistArtworkURLChangeUpdatesOnlyCurrentMembersOfSharedCover() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await contentStore(directory: directory, userID: 42)
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil),
                                        credential: try .init(musicU: "test"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
                                     validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil },
                                     loadAvatar: { _ in Data() }, clearAvatarCache: {}, artists: store)
        await account.restoreCachedContent()
        let shared = try XCTUnwrap(URL(string: "https://artwork.test/\(UUID().uuidString).png"))
        let replacement = try XCTUnwrap(URL(string: "https://artwork.test/\(UUID().uuidString).png"))
        ArtistContentProtocol.state.withLock { $0.artworkURL = shared }
        let container = AppContainer()
        let player = container.player
        defer { player.shutdownPlayback() }
        player.restoreOnlineIdentity(ownerID: "42")
        let integration = ArtistMusicIntegration(account: account, container: container)
        integration.connect()
        await store.loadArtistSongs(id: 7)
        await store.loadArtistSongs(id: 8)
        let first = try XCTUnwrap(integration.artistDetail(7)?.songs.first)
        let second = try XCTUnwrap(integration.artistDetail(8)?.songs.first)
        let sharedID = try XCTUnwrap(first.artwork.loadID)
        XCTAssertEqual(second.artwork.loadID, sharedID)
        var queuedSecond = second
        queuedSecond.artwork = .missing
        player.appendLater([first, queuedSecond])

        ArtistContentProtocol.state.withLock { $0.artworkURL = replacement }
        await store.loadArtistSongs(id: 7, force: true)
        let replacementID = try XCTUnwrap(integration.artistDetail(7)?.songs.first?.artwork.loadID)
        XCTAssertNotEqual(replacementID, sharedID)
        XCTAssertEqual(player.queue.map { $0.artwork.loadID }, [sharedID, nil])
        store.onArtworkChange?([shared])
        XCTAssertEqual(player.queue.map { $0.artwork.loadID }, [sharedID, sharedID])
        store.onArtworkChange?([replacement])
        XCTAssertEqual(player.queue.map { $0.artwork.loadID }, [replacementID, sharedID])
        await store.invalidate()
    }

    func testFailedRefreshPreservesArtistAndRetryClearsError() async throws {
        let store = try await contentStore()
        await store.loadArtistSongs(id: 7)
        ArtistContentProtocol.state.withLock { $0.offline = true }
        await store.loadArtistSongs(id: 7, force: true)
        XCTAssertEqual(store.details[7]?.songs.map(\.id), [70])
        XCTAssertNotNil(store.errors["artist:7"])
        ArtistContentProtocol.state.withLock { $0.offline = false }
        await store.loadArtistSongs(id: 7)
        XCTAssertNil(store.errors["artist:7"])
        XCTAssertEqual(store.details[7]?.songs.map(\.id), [70])
        await store.invalidate()
    }

    func testAlbumWithoutCachedTrackNumbersRefreshesAndPublishesNumbersAfterOfflineRetry() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let album = NeteaseArtistAlbum(id: 8, title: "Album", artist: "Artist", artworkURL: nil,
                                      publishTime: nil, type: "Album", trackCount: 3)
        let songs = (80...82).map { NeteaseMusicSong(id: Int64($0), title: "Song \($0)", artist: "Artist",
                                                   album: "Album", artworkURL: nil, duration: 1, albumID: 8) }
        try await cache.save(ArtistAlbumPageFixture(detail: .init(album: album, songs: songs), refreshedAt: Date()), scope: "public", key: "album:8")
        let store = try await contentStore(directory: directory)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
                                    validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
                                    cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, artists: store)
        let integration = ArtistMusicIntegration(account: account)
        integration.connect()
        ArtistContentProtocol.state.withLock { $0.offline = true }
        await store.loadAlbum(id: 8)
        XCTAssertEqual(store.albums[8]?.songs, songs, "The cached album remains available during a failed refresh")
        XCTAssertEqual(integration.albumDetail(8)?.songs.count, 3)
        XCTAssertNotNil(store.errors["album:8"])
        ArtistContentProtocol.state.withLock { $0.offline = false }
        await store.loadAlbum(id: 8)
        XCTAssertNil(store.errors["album:8"])
        XCTAssertEqual(integration.albumDetail(8)?.songs.map(\.trackNumber), [7, 8, 1])
        XCTAssertEqual(integration.albumDetail(8)?.songs.map(\.discNumber), [1, 1, 2])
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/eapi/v1/album/8", "/eapi/v1/album/8"])
        await store.loadAlbum(id: 8)
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths.count }, 2, "Updated track metadata remains fresh")
        await store.invalidate()
    }

    func testFreshAlbumCacheWithTrackNumbersNeedsNoRequest() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let album = NeteaseArtistAlbum(id: 8, title: "Album", artist: "Artist", artworkURL: nil,
                                      publishTime: nil, type: "Album", trackCount: 1)
        let song = NeteaseMusicSong(id: 80, title: "Song", artist: "Artist", album: "Album", artworkURL: nil,
                                   duration: 1, albumID: 8, trackNumber: 7, discNumber: 2)
        try await cache.save(ArtistAlbumPageFixture(detail: .init(album: album, songs: [song]), refreshedAt: Date()), scope: "public", key: "album:8")
        let store = try await contentStore(directory: directory)
        await store.loadAlbum(id: 8)
        XCTAssertEqual(store.albums[8]?.songs, [song])
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty })
        await store.invalidate()
    }

    func testArtistPageRestoresFreshnessAndAccountScope() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let artist = NeteaseArtistReference(id: 7, name: "Cached", artworkURL: nil)
        let detail = NeteaseArtistDetail(artist: artist, biography: "Saved", songs: [])
        let page = ArtistPageFixture(detail: detail, biography: "Saved", releases: [], similar: [], refreshedAt: ["artist:7": Date()])
        try await cache.save(page, scope: "42", key: "artist:7")
        let store = try await contentStore(directory: directory, userID: 42)
        XCTAssertNil(store.details[7], "Activation restores the library summary without opening artist pages")
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(store.details[7]?.artist.name, "Cached")
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty })
        await store.activate(.init(profile: .init(userID: 43, nickname: "Other", avatarURL: nil), credential: try .init(musicU: "other")), refresh: false)
        XCTAssertNil(store.details[7])
        XCTAssertTrue(store.cachedSongs.isEmpty)
        await store.activate(.init(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test")), refresh: false)
        XCTAssertNil(store.details[7])
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(store.details[7]?.biography, "Saved")
        await store.invalidate()
    }

    func testExpiredArtistPageRefreshesOnlyRequestedResource() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let detail = NeteaseArtistDetail(artist: .init(id: 7, name: "Old", artworkURL: nil), biography: "Full biography", songs: [])
        try await cache.save(ArtistPageFixture(detail: detail, biography: "Full biography", releases: [], similar: [],
                                              refreshedAt: ["artist:7": Date().addingTimeInterval(-301)]), scope: "public", key: "artist:7")
        let store = try await contentStore(directory: directory)
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(store.details[7]?.artist.name, "Artist 7")
        XCTAssertEqual(store.details[7]?.biography, "Full biography")
        XCTAssertEqual(ArtistContentProtocol.state.withLock { $0.paths }, ["/eapi/v1/artist/7"])
        await store.invalidate()
    }

    func testActivationOnlyRestoresSubscriptionsAndDemandLoadsOnePage() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let artist = NeteaseArtistReference(id: 7, name: "Cached artist", artworkURL: nil)
        let album = NeteaseArtistAlbum(id: 8, title: "Cached album", artist: "Cached artist", artworkURL: nil,
                                      publishTime: nil, type: "Album", trackCount: 0)
        try await cache.save(ArtistSubscriptionsFixture(artists: [artist], albums: [album], refreshedAt: [:]), scope: "42", key: "subscriptions")
        try await cache.save(ArtistPageFixture(detail: .init(artist: artist, biography: "Saved", songs: []), biography: "Saved",
                                              releases: [], similar: [], refreshedAt: ["artist:7": Date()]), scope: "42", key: "artist:7")
        try await cache.save(ArtistAlbumPageFixture(detail: .init(album: album, songs: []), refreshedAt: Date().addingTimeInterval(-301)), scope: "42", key: "album:8")
        try await cache.save("Unrelated page remains unopened", scope: "42", key: "artist:99")
        let store = try await contentStore(directory: directory, userID: 42)
        XCTAssertEqual(store.subscribedArtists.map(\.id), [7])
        XCTAssertEqual(store.subscribedAlbums.map(\.id), [8])
        XCTAssertTrue(store.details.isEmpty)
        XCTAssertTrue(store.albums.isEmpty)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        let unopened = try await cache.load(String.self, scope: "42", key: "artist:99")
        XCTAssertEqual(unopened, "Unrelated page remains unopened")
        await store.loadArtistSongs(id: 7)
        XCTAssertEqual(store.details.keys.sorted(), [7])
        XCTAssertTrue(store.albums.isEmpty)
        let albumReady = await store.prepareAlbumPlayback(id: 8)
        XCTAssertTrue(albumReady)
        XCTAssertEqual(store.albums[8]?.album.title, "Cached album")
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty }, "Playback reuses the cached complete album")
        await store.invalidate()
    }

    func testArtistPlaybackUsesExpiredDiskPageWithoutOtherRequests() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let detail = NeteaseArtistDetail(artist: .init(id: 7, name: "Cached", artworkURL: nil), biography: "Saved", songs: [])
        try await cache.save(ArtistPageFixture(detail: detail, biography: "Saved", releases: nil, similar: nil,
                                              refreshedAt: ["artist:7": Date().addingTimeInterval(-301)]), scope: "public", key: "artist:7")
        let store = try await contentStore(directory: directory)
        var publications = 0
        store.onChange = { publications += 1 }
        async let first = store.prepareArtistPlayback(id: 7)
        async let second = store.prepareArtistPlayback(id: 7)
        let results = await (first, second)
        XCTAssertTrue(results.0 && results.1)
        XCTAssertEqual(store.details[7]?.artist.name, "Cached")
        XCTAssertEqual(publications, 1)
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty })
        await store.invalidate()
    }

    func testCachedSongLookupReturnsOnlyRequestedAccountSongsWithoutOpeningRoutes() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        let artist = NeteaseArtistReference(id: 7, name: "Cached artist", artworkURL: nil)
        let artistSong = NeteaseMusicSong(id: 70, title: "Artist song", artist: artist.name, album: "Album", artworkURL: nil, duration: 1)
        let unrelated = NeteaseMusicSong(id: 71, title: "Unrequested song", artist: artist.name, album: "Album", artworkURL: nil, duration: 1)
        let albumSong = NeteaseMusicSong(id: 80, title: "Album song", artist: artist.name, album: "Album", artworkURL: nil, duration: 1)
        let otherAccount = NeteaseMusicSong(id: 90, title: "Other account", artist: artist.name, album: "Album", artworkURL: nil, duration: 1)
        let album = NeteaseArtistAlbum(id: 8, title: "Album", artist: artist.name, artworkURL: nil, publishTime: nil, type: "Album", trackCount: 1)
        try await cache.save(ArtistPageFixture(detail: .init(artist: artist, biography: "", songs: [artistSong, unrelated]), biography: nil,
                                              releases: nil, similar: nil, refreshedAt: ["artist:7": Date()]), scope: "42", key: "artist:7")
        try await cache.save(ArtistAlbumPageFixture(detail: .init(album: album, songs: [albumSong]), refreshedAt: nil), scope: "42", key: "album:8")
        try await cache.save(ArtistAlbumPageFixture(detail: .init(album: album, songs: [otherAccount]), refreshedAt: nil), scope: "43", key: "album:8")
        let store = try await contentStore(directory: directory, userID: 42)
        var publications = 0
        store.onChange = { publications += 1 }
        let songs = await store.restoreCachedSongs(ids: [70, 80, 90])
        XCTAssertEqual(songs, [artistSong, albumSong])
        XCTAssertTrue(store.details.isEmpty)
        XCTAssertTrue(store.albums.isEmpty)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertEqual(publications, 0)
        XCTAssertTrue(ArtistContentProtocol.state.withLock { $0.paths.isEmpty })
        await store.loadArtistSongs(id: 7)
        try await cache.remove(scope: "42", key: "artist:7")
        let memorySongs = await store.restoreCachedSongs(ids: [70])
        XCTAssertEqual(memorySongs, [artistSong], "Existing resolved songs are reused without needing their disk page")
        let cancelled = Task { await store.restoreCachedSongs(ids: [70, 80]) }
        cancelled.cancel()
        let cancelledSongs = await cancelled.value
        XCTAssertTrue(cancelledSongs.isEmpty)
        await store.invalidate()
    }

    func testCachedSongLookupStopsDecodingAfterFirstMatchInCacheKeyOrder() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = NeteasePageCache(directory: directory.appendingPathComponent("Pages"))
        func page(artistID: Int64, title: String) -> ArtistPageFixture {
            let artist = NeteaseArtistReference(id: artistID, name: "Artist \(artistID)", artworkURL: nil)
            let song = NeteaseMusicSong(id: 70, title: title, artist: artist.name, album: "Album",
                                        artworkURL: nil, duration: 1)
            return ArtistPageFixture(detail: .init(artist: artist, biography: "", songs: [song]),
                                     biography: nil, releases: nil, similar: nil, refreshedAt: [:])
        }
        try await cache.save(page(artistID: 2, title: "Later match"), scope: "42", key: "artist:2")
        try await cache.save("Unvisited page", scope: "42", key: "artist:99")
        try await cache.save("Visited malformed page", scope: "42", key: "artist:0")
        try await cache.save(page(artistID: 10, title: "First match"), scope: "42", key: "artist:10")
        let store = try await contentStore(directory: directory, userID: 42)
        let songs = await store.restoreCachedSongs(ids: [70])
        let skipped = try await cache.load(String.self, scope: "42", key: "artist:99")
        let malformed = try await cache.load(String.self, scope: "42", key: "artist:0")
        XCTAssertEqual(songs.map(\.title), ["First match"])
        XCTAssertEqual(skipped, "Unvisited page")
        XCTAssertNil(malformed)
        await store.invalidate()
    }

}

private final class ArtistStoreProtocol: URLProtocol, @unchecked Sendable {
    static let state = Mutex((false, 0, [String]()))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let offline = Self.state.withLock { value in value.1 += 1; value.2.append(request.url!.path); return value.0 }
        if offline { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let body = #"{"code":200,"data":[],"hasMore":false}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct ArtistPageFixture: Codable, Sendable {
    let detail: NeteaseArtistDetail?
    let biography: String?
    let releases: [NeteaseArtistAlbum]?
    let similar: [NeteaseArtistReference]?
    let refreshedAt: [String: Date]
}

private final class ArtistContentProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var paths: [String] = []
        var offline = false
        var emptySongs = false
        var artworkURL: URL?
        var portraitURL: URL?
        var artworkData: Data?
        var pendingArtwork: [ArtistContentProtocol] = []
        var onArtworkRequest: (@Sendable () -> Void)?
    }
    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let offline = Self.state.withLock { $0.paths.append(path); return $0.offline }
        if offline { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        if request.url?.pathExtension == "png" {
            let (data, callback) = Self.state.withLock { state in
                if state.artworkData == nil { state.pendingArtwork.append(self) }
                return (state.artworkData, state.onArtworkRequest)
            }
            callback?()
            if let data { deliverArtwork(data) }
            return
        }
        let body: String
        let emptySongs = Self.state.withLock { $0.emptySongs }
        let artwork = Self.state.withLock { $0.artworkURL }.map { ",\"picUrl\":\"\($0.absoluteString)\"" } ?? ""
        if path == "/eapi/artist/head/info/get" {
            let avatar = Self.state.withLock { $0.portraitURL }.map { "\"\($0.absoluteString)\"" } ?? "null"
            body = """
            {"code":200,"data":{"artist":{"id":7,"avatar":\(avatar)}}}
            """
        } else if path.contains("/v1/artist/"), let id = Int(path.split(separator: "/").last ?? "") {
            let songs = emptySongs ? "[]" : """
            [{"id":\(id * 10),"name":"Song \(id * 10)","ar":[{"id":\(id),"name":"Artist \(id)"}],"al":{"id":1,"name":"Album"\(artwork)},"dt":1000}]
            """
            body = """
            {"code":200,"artist":{"id":\(id),"name":"Artist \(id)","briefDesc":"Brief"},"hotSongs":\(songs)}
            """
        } else if path == "/eapi/v1/album/8" {
            body = #"{"code":200,"album":{"id":8,"name":"Album","size":3},"songs":[{"id":80,"name":"Song 80","ar":[{"id":7,"name":"Artist"}],"al":{"id":8,"name":"Album"},"dt":1000,"no":7,"cd":"01"},{"id":81,"name":"Song 81","ar":[{"id":7,"name":"Artist"}],"al":{"id":8,"name":"Album"},"dt":1000,"no":8,"cd":"01"},{"id":82,"name":"Song 82","ar":[{"id":7,"name":"Artist"}],"al":{"id":8,"name":"Album"},"dt":1000,"no":1,"cd":"02"}]}"#
        } else if path.hasSuffix("/artist/introduction") {
            body = #"{"code":200,"briefDesc":"Full biography","introduction":[]}"#
        } else if path.contains("/artist/albums/") {
            body = #"{"code":200,"hotAlbums":[],"more":false}"#
        } else if path.hasSuffix("/discovery/simiArtist") {
            body = #"{"code":200,"artists":[]}"#
        } else {
            body = #"{"code":200,"data":[],"hasMore":false}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    static func finishArtwork(_ data: Data) {
        let pending = state.withLock { state in
            state.artworkData = data
            let pending = state.pendingArtwork
            state.pendingArtwork = []
            return pending
        }
        for request in pending { request.deliverArtwork(data) }
    }
    private func deliverArtwork(_ data: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "image/png"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        Self.state.withLock { $0.pendingArtwork.removeAll { $0 === self } }
    }
}

private struct ArtistSubscriptionsFixture: Codable, Sendable {
    let artists: [NeteaseArtistReference]
    let albums: [NeteaseArtistAlbum]
    let refreshedAt: [String: Date]
}
private struct ArtistAlbumPageFixture: Codable, Sendable {
    let detail: NeteaseArtistAlbumDetail
    let refreshedAt: Date?
}


private final class SubscriptionRaceProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var blockFirst: Set<String> = []
        var onBlocked: (@Sendable () -> Void)?
        var pending: [String: SubscriptionRaceProtocol] = [:]
    }

    static let state = Mutex(State())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url!.path
        let onBlocked = Self.state.withLock { state -> (@Sendable () -> Void)? in
            guard state.blockFirst.remove(path) != nil else { return nil }
            state.pending[path] = self
            return state.onBlocked
        }
        if let onBlocked { onBlocked(); return }

        let body: String
        switch path {
        case "/eapi/artist/sublist":
            body = #"{"code":200,"data":[{"id":7,"name":"Confirmed artist"}],"hasMore":false}"#
        case "/eapi/album/sublist":
            body = #"{"code":200,"data":[{"id":8,"name":"Confirmed album"}],"hasMore":false}"#
        case "/eapi/user/playlist":
            body = #"{"code":200,"playlist":[{"id":11,"name":"Confirmed playlist","creator":{"userId":99,"nickname":"Other"},"trackCount":0,"subscribed":true}],"more":false}"#
        default:
            body = #"{"code":200,"ids":[]}"#
        }
        deliver(body)
    }

    static func release(_ path: String, body: String) {
        let request = state.withLock { $0.pending.removeValue(forKey: path) }
        request?.deliver(body)
    }

    private func deliver(_ body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        let path = request.url!.path
        Self.state.withLock { if $0.pending[path] === self { $0.pending[path] = nil } }
    }
}
