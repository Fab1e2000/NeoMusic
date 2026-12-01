import XCTest
@testable import NeoMusic

@MainActor final class HomeRetainedPlaylistTests: XCTestCase {
    func testExplicitRetentionRestoresOnlyForOwnerAndDeduplicates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("playlists.json")
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        await library.flushPersistence()
        let item = LibraryPlaylistItem(id: "netease-playlist:1:42", title: "Recommended", artwork: .playlist, sourceOwnerID: "1", subtitle: "Author")
        XCTAssertTrue(library.playlists.isEmpty)
        library.retainOnlinePlaylist(item, songs: [])
        await library.flushPersistence()
        library.togglePin(item.id)
        await library.flushPersistence()
        library.replaceOnlinePlaylists(items: [item, item], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlists.count, 1)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await library.flushPersistence()
        XCTAssertTrue(library.playlists.isEmpty)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "2")
        await library.flushPersistence()
        XCTAssertTrue(library.playlists.isEmpty)
        library.retainOnlinePlaylist(item, songs: [])
        await library.flushPersistence()
        XCTAssertTrue(library.playlists.isEmpty)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlists.map(\.id), [item.id])
        XCTAssertTrue(try XCTUnwrap(library.playlists.first).isPinned)
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        restored.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        await restored.flushPersistence()
        XCTAssertEqual(restored.playlists.map(\.id), [item.id])
    }

    func testExpiredCredentialClearsPrivateDetailAndPublishesGuestFeedWithProfileRetained() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func feed(title: String, id: Int64) -> NeteaseHomeFeed {
            let block = NeteaseHomeFeed.Block(blockCode: "HOMEPAGE_BLOCK_OFFICIAL_PLAYLIST",
                uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                creatives: [.init(creativeId: title, creativeType: nil, uiElement: nil,
                    resources: [.init(type: "list", id: id, title: title, artist: "Fixture", image: nil)])])
            return .init(blocks: [block], hasMore: false, cursor: nil)
        }
        let pages = NeteasePageCache(directory: directory)
        try await pages.save(feed(title: "Private feed", id: 7), scope: "42", key: "feed")
        try await pages.save(feed(title: "Guest feed", id: 8), scope: "public", key: "feed")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeRetainedOfflineProtocol.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        let home = NeteaseHomeStore(client: .init(transport: .init(session: network)), directory: directory)
        let profile = NeteaseProfile(userID: 42, nickname: "Retained", avatarURL: nil)
        let saved = NeteaseSavedSession(profile: profile, credential: try .init(musicU: "fixture"))
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, home: home)
        let container = AppContainer()
        let integration = HomeMusicIntegration(account: account, container: container)
        integration.connect()
        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()
        XCTAssertEqual(home.userID, 42)
        let route = "home:playlist:7"
        integration.prepareNavigation(.init(route: .playlist(route), ownerID: "42", title: "Private detail", artwork: .playlist))
        XCTAssertEqual(integration.detailLibrary.playlist(route)?.title, "Private detail")
        XCTAssertTrue(integration.model.sections.flatMap(\.items).contains { $0.title == "Private feed" })

        await account.revalidate()
        await home.refresh(force: false)

        XCTAssertEqual(account.validationState, .requiresLogin)
        XCTAssertEqual(account.profile, profile)
        XCTAssertNil(account.sessionOwnerID)
        XCTAssertNil(integration.model.navigationOwnerID)
        XCTAssertNil(container.playbackAccountID)
        XCTAssertTrue(integration.model.isGuest)
        XCTAssertEqual(integration.detailLibrary.playlist(route)?.title, "播放列表")
        XCTAssertTrue(integration.detailLibrary.songs(in: route).isEmpty)
        let titles = integration.model.sections.flatMap(\.items).map(\.title)
        XCTAssertTrue(titles.contains("Guest feed"))
        XCTAssertFalse(titles.contains("Private feed"))
    }

    func testExternalDetailsStayInTheirMemoryLibrary() {
        let details = PlaylistLibrary(playlists: [])
        let item = LibraryPlaylistItem(id: "home:playlist:42", title: "Detail", artwork: .playlist, isReadOnlyContent: true)
        details.setExternalCollection(item: item, songs: [], error: "Retry")
        XCTAssertEqual(details.onlineErrors[item.id], "Retry")
        details.setExternalCollection(item: item, songs: [])
        XCTAssertNil(details.onlineErrors[item.id])
        XCTAssertEqual(details.playlists.count, 1)
    }
}


private final class HomeRetainedOfflineProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
