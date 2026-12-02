import XCTest
import Observation
import Synchronization
@testable import NeoMusic

@MainActor final class NeteaseHomeTests: XCTestCase {
    func testMissingFailedHomeSectionKeepsItsPlaceAndCachedSectionKeepsItsItems() {
        let chart = feedBlock("HOMEPAGE_BLOCK_TOPLIST", id: 12, title: "排行榜")
        let feed = NeteaseHomeFeed(blocks: [chart], hasMore: false, cursor: nil)
        let issues: [HomeFeedIssue] = [
            .init(id: "feed", title: "推荐内容", message: "Failed", sectionID: nil),
            .init(id: "recommendations", title: "推荐歌单", message: "Failed", sectionID: "recommendedPlaylists"),
            .init(id: "charts", title: "排行榜", message: "Failed", sectionID: "charts")
        ]
        let sections = HomeMusicIntegration.feedSections(feed, issues: issues, artwork: { _ in .missing })
        XCTAssertEqual(sections.map(\.id), ["recommendedPlaylists", "charts"])
        XCTAssertEqual(sections.first?.title, "推荐歌单")
        XCTAssertTrue(sections.first?.items.isEmpty == true)
        XCTAssertEqual(sections.last?.items.map(\.id), ["list/12"])
    }

    func testSourceRetriesRequestOnlyTheirOwnEndpoint() async throws {
        let endpoints: [(NeteaseHomeStore.RetrySource, String)] = [
            (.feed, "/eapi/homepage/block/page"),
            (.recommendations, "/eapi/v1/discovery/recommend/resource"),
            (.charts, "/eapi/toplist"),
            (.followedReleases, "/eapi/sub/artist/new/works/song/list"),
            (.newSongs, "/eapi/v1/discovery/new/songs")
        ]
        for (source, path) in endpoints {
            let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let network = try paginationNetwork(count: 1)
            defer { network.invalidateAndCancel() }
            let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
            await store.activate(try savedSession(), refresh: false)
            await store.retry(source)
            XCTAssertEqual(HomePaginationProtocol.state.withLock { $0.paths }, [path], source.rawValue)
            XCTAssertTrue(store.refreshingSources.isEmpty)
            await store.flush()
        }
    }

    func testSourceRetryAndWholeRefreshShareTheSamePendingRequest() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let chartsPath = "/eapi/toplist"
        let started = expectation(description: "Charts retry started")
        let feedStarted = expectation(description: "Whole refresh started")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(chartsPath)
            $0.started = { path in
                if path == chartsPath { started.fulfill() }
                if path == "/eapi/homepage/block/page" { feedStarted.fulfill() }
            }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let first = Task { await store.retry(.charts) }
        await fulfillment(of: [started], timeout: 3)
        let duplicate = Task { await store.retry(.charts) }
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [feedStarted], timeout: 3)
        XCTAssertEqual(store.refreshingSources.contains(.charts), true)
        HomePaginationProtocol.release(chartsPath)
        await first.value; await duplicate.value; await refresh.value
        XCTAssertEqual(HomePaginationProtocol.count(chartsPath), 1)
        XCTAssertTrue(store.refreshingSources.isEmpty)
        await store.flush()
    }

    func testCancelledSourceRetryCanBeRetriedWithoutPublishingAnError() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let started = expectation(description: "Source retry started")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let retry = Task { await store.retry(.feed) }
        await fulfillment(of: [started], timeout: 3)
        retry.cancel()
        await retry.value
        XCTAssertNil(store.feedError)
        XCTAssertTrue(store.refreshingSources.isEmpty)
        HomePaginationProtocol.state.withLock { $0.started = { _ in } }
        HomePaginationProtocol.release(path)
        await store.retry(.feed)
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        XCTAssertNotNil(store.feed)
        await store.flush()
    }

    func testAccountSwitchCancelsSourceRetryAndClearsItsState() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/toplist"
        let started = expectation(description: "Charts source started")
        let stopped = expectation(description: "Charts source cancelled")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let retry = Task { await store.retry(.charts) }
        await fulfillment(of: [started], timeout: 3)
        await store.activate(try savedSession(99), refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        await retry.value
        HomePaginationProtocol.release(path)
        XCTAssertEqual(store.userID, 99)
        XCTAssertNil(store.charts)
        XCTAssertNil(store.chartsError)
        XCTAssertTrue(store.refreshingSources.isEmpty)
    }

    func testLocalRetryPreservesCachedContentAndOtherSourceErrors() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/toplist"
        let charts = Data(#"{"code":200,"list":[{"id":12,"name":"Saved chart"}]}"#.utf8)
        HomePaginationProtocol.state.withLock { $0.responses[path] = charts }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        await store.retry(.charts)
        let saved = store.charts
        HomePaginationProtocol.state.withLock { $0.failures.formUnion([path, "/eapi/homepage/block/page"]) }
        await store.retry(.charts)
        await store.retry(.feed)
        XCTAssertEqual(store.charts, saved)
        XCTAssertEqual(HomeMusicIntegration.feedIssues(store).map(\.id), ["feed", "charts"])
        let started = expectation(description: "Local retry started")
        HomePaginationProtocol.state.withLock {
            $0.failures.remove(path); $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let retry = Task { await store.retry(.charts) }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(HomeMusicIntegration.feedIssues(store).first(where: { $0.id == "charts" })?.isRetrying, true)
        XCTAssertEqual(store.charts, saved)
        HomePaginationProtocol.release(path)
        await retry.value
        XCTAssertEqual(HomeMusicIntegration.feedIssues(store).map(\.id), ["feed"])
        XCTAssertEqual(store.charts, saved)
        await store.flush()
    }

    func testRefreshReadsAllPagesAndReplacesSnapshotWithoutAccumulating() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let old = NeteaseHomeFeed(blocks: [feedBlock("OLD", id: 99)], hasMore: false, cursor: nil)
        let pages = NeteasePageCache(directory: root)
        try await pages.save(old, scope: "42", key: "feed")
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        HomePaginationProtocol.state.withLock {
            $0.sequences[path] = [feedResponse("FIRST", id: 1, cursor: "one"), feedResponse("SCENE", id: 2)]
        }
        await store.refresh()
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        XCTAssertEqual(store.feed?.blocks.map(\.blockCode), ["FIRST", "SCENE"])
        XCTAssertEqual(store.feed?.hasMore, false)
        XCTAssertNil(store.feed?.cursor)
        HomePaginationProtocol.state.withLock { $0.responses[path] = feedResponse("NEW", id: 3) }
        await store.refresh()
        XCTAssertEqual(store.feed?.blocks.map(\.blockCode), ["NEW"])
        await store.flush()
        let restored = try await pages.load(NeteaseHomeFeed.self, scope: "42", key: "feed")
        XCTAssertEqual(restored, store.feed)
        let requests = HomePaginationProtocol.count(path)
        await store.refresh(force: false)
        XCTAssertEqual(HomePaginationProtocol.count(path), requests)
    }

    func testRefreshStopsAtRepeatedCursorOrNoAdditionalResources() async throws {
        for repeatsCursor in [true, false] {
            let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let network = try paginationNetwork(count: 1)
            defer { network.invalidateAndCancel() }
            let path = "/eapi/homepage/block/page"
            HomePaginationProtocol.state.withLock {
                $0.sequences[path] = [feedResponse("FIRST", id: 1, cursor: "one"),
                    feedResponse("FIRST", id: repeatsCursor ? 2 : 1, cursor: repeatsCursor ? "one" : "two")]
            }
            let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
            await store.activate(try savedSession(), refresh: false)
            await store.refresh()
            XCTAssertEqual(HomePaginationProtocol.count(path), 2)
            XCTAssertNil(store.feedError)
            XCTAssertEqual(store.feed?.hasMore, false)
            XCTAssertEqual(store.feed?.blocks.first?.resources.count, repeatsCursor ? 2 : 1)
            await store.flush()
        }
    }

    func testLaterPageFailurePreservesCompleteSnapshotAndSuccessfulEmptyClearsIt() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let old = NeteaseHomeFeed(blocks: [feedBlock("OLD", id: 9)], hasMore: false, cursor: nil)
        let pages = NeteasePageCache(directory: root)
        try await pages.save(old, scope: "42", key: "feed")
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        HomePaginationProtocol.state.withLock {
            $0.sequences[path] = [feedResponse("NEW", id: 1, cursor: "one"), Data(#"{"code":503}"#.utf8)]
        }
        await store.refresh()
        XCTAssertEqual(store.feed, old)
        XCTAssertNotNil(store.feedError)
        await store.flush()
        let preserved = try await pages.load(NeteaseHomeFeed.self, scope: "42", key: "feed")
        XCTAssertEqual(preserved, old)
        HomePaginationProtocol.state.withLock { $0.responses[path] = Data(#"{"code":200,"data":{"blocks":[],"hasMore":false}}"#.utf8) }
        await store.refresh()
        XCTAssertTrue(store.feed?.blocks.isEmpty == true)
        XCTAssertNil(store.feedError)
    }

    func testColdFeedPublishesFirstPageBeforeLaterFailure() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let secondPage = expectation(description: "The second page is waiting")
        HomePaginationProtocol.state.withLock {
            $0.sequences[path] = [feedResponse("FIRST", id: 1, cursor: "one")]
            $0.responses[path] = Data(#"{"code":503}"#.utf8)
            $0.started = { request in
                guard request == path else { return }
                if HomePaginationProtocol.count(path) == 1 {
                    _ = HomePaginationProtocol.state.withLock { $0.blocked.insert(path) }
                } else {
                    secondPage.fulfill()
                }
            }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [secondPage], timeout: 3)
        XCTAssertEqual(store.feed?.blocks.map(\.blockCode), ["FIRST"])
        XCTAssertNil(store.feedError)
        HomePaginationProtocol.release(path)
        await refresh.value
        XCTAssertEqual(store.feed?.blocks.map(\.blockCode), ["FIRST"])
        XCTAssertNotNil(store.feedError)
        await store.flush()
    }

    func testLoginCompletesAndLogoutCancelsBlockedHomeRefresh() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let started = expectation(description: "Home starts refreshing")
        let newSongsStarted = expectation(description: "New songs request begins while Home awaits the feed")
        let stopped = expectation(description: "Home stops on logout")
        let completed = expectation(description: "Login finishes while Home awaits the response")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { request in
                if request == path { started.fulfill() }
                if request == "/eapi/v1/discovery/new/songs" { newSongsStarted.fulfill() }
            }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let home = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        let session = try savedSession()
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, home: home)
        let login = Task {
            try await account.completeLogin(credential: session.credential)
            completed.fulfill()
        }
        await fulfillment(of: [completed, started, newSongsStarted], timeout: 3)
        XCTAssertEqual(account.restoredPlaybackIdentity, .signedIn("42"))
        XCTAssertFalse(account.isAuthenticating)
        XCTAssertNil(home.feed)
        try await account.logout()
        await fulfillment(of: [stopped], timeout: 3)
        try await login.value
        XCTAssertNil(home.userID)
        XCTAssertNil(home.feed)
    }

    func testChangingCredentialCancelsRoamingContinuation() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        let started = expectation(description: "Continuation started")
        let stopped = expectation(description: "Continuation cancelled")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        let initial = try savedSession()
        await store.activate(initial, refresh: false)
        let continuation = Task { try await store.nextRoamingSongs() }
        await fulfillment(of: [started], timeout: 3)
        let replacement = NeteaseSavedSession(profile: initial.profile, credential: try .init(musicU: "replacement"))
        await store.activate(replacement, refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        HomePaginationProtocol.release(path)
        if case .success = await continuation.result { XCTFail("The old continuation should be cancelled") }
        XCTAssertEqual(store.userID, initial.profile.userID)
    }

    func testExplicitRefreshCancelsPassiveRequestThenPerformsNewRefresh() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let started = expectation(description: "Passive feed request started")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let passive = Task { await store.refresh(force: false) }
        await fulfillment(of: [started], timeout: 3)
        HomePaginationProtocol.state.withLock {
            $0.started = { _ in }
            $0.blocked.remove(path)
            $0.responses[path] = feedResponse("FRESH", id: 1)
        }
        await store.refresh(force: true)
        await passive.value
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        XCTAssertEqual(store.feed?.blocks.first?.blockCode, "FRESH")
        XCTAssertNil(store.feedError)
    }

    func testFeedRefreshCancelledWhenAccountChanges() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/homepage/block/page"
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let started = expectation(description: "Feed refresh started")
        let stopped = expectation(description: "Feed refresh cancelled")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [started], timeout: 3)
        await store.activate(try savedSession(99), refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        await refresh.value
        HomePaginationProtocol.release(path)
        XCTAssertNil(store.feed)
        XCTAssertNil(store.feedError)
        XCTAssertEqual(store.userID, 99)
    }

    func testSupplementalCacheIsolationAndNativeFeedPrecedence() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pages = NeteasePageCache(directory: root)
        let charts = feedBlock("NEOMUSIC_CHARTS", id: 8)
        let followed = feedBlock("NEOMUSIC_FOLLOWED_RELEASES", id: 9)
        let native = NeteaseHomeFeed(blocks: [feedBlock("HOMEPAGE_BLOCK_TOPLIST", id: 7)], hasMore: false, cursor: nil)
        try await pages.save(native, scope: "42", key: "feed")
        try await pages.save(charts, scope: "42", key: "home-charts")
        try await pages.save(followed, scope: "42", key: "home-followed")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeFailureProtocol.self]
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: URLSession(configuration: config))), directory: root)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertEqual(store.displayFeedBlocks.map(\.blockCode), ["HOMEPAGE_BLOCK_TOPLIST", "NEOMUSIC_FOLLOWED_RELEASES"])
        await store.refresh()
        XCTAssertEqual(store.charts, charts)
        XCTAssertEqual(store.followedReleases, followed)
        XCTAssertNotNil(store.chartsError)
        XCTAssertNotNil(store.followedReleasesError)
        await store.activate(try savedSession(99), refresh: false)
        XCTAssertNil(store.charts)
        XCTAssertNil(store.followedReleases)
        XCTAssertTrue(store.displayFeedBlocks.isEmpty)
    }

    func testFixedCategoryOrderPrefersUsableFeedAndHidesUnknownOrEmptyBlocks() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pages = NeteasePageCache(directory: root)
        let blocks = [feedBlock("HOMEPAGE_BLOCK_OFFICIAL_PLAYLIST", id: 8), feedBlock("UNKNOWN", id: 9),
                      feedBlock("HOMEPAGE_BLOCK_MGC_PLAYLIST", id: 4), feedBlock("HOMEPAGE_BLOCK_PLAYLIST_RCMD", id: 3),
                      feedBlock("HOMEPAGE_BLOCK_TOPLIST", id: 5)]
        try await pages.save(NeteaseHomeFeed(blocks: blocks, hasMore: false, cursor: nil), scope: "42", key: "feed")
        try await pages.save(feedBlock("NEOMUSIC_CHARTS", id: 50), scope: "42", key: "home-charts")
        let store = NeteaseHomeStore(directory: root)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertEqual(store.displayFeedBlocks.compactMap(\.category), [.recommendedPlaylists, .radarPlaylists, .charts, .scenePlaylists])
        XCTAssertEqual(store.displayFeedBlocks.first(where: { $0.category == .charts })?.resources.first?.numericID, 5)
        let refreshedTitle = feedBlock("HOMEPAGE_BLOCK_MGC_PLAYLIST", id: 40, title: "新的雷达标题")
        XCTAssertEqual(refreshedTitle.id, blocks[2].id)
    }

    func testDifferentSongRecommendationBasesRemainSeparateAcrossPages() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func block(_ title: String, id: Int64) -> NeteaseHomeFeed.Block {
            .init(blockCode: "HOMEPAGE_BLOCK_STYLE_RCMD", uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
                  creatives: [.init(creativeId: String(id), creativeType: nil, uiElement: nil,
                                    resources: [.init(song: .init(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 1))])])
        }
        let first = NeteaseHomeFeed(blocks: [block("根据《A》推荐", id: 1)], hasMore: true, cursor: "next")
        let second = NeteaseHomeFeed(blocks: [block("根据《B》推荐", id: 2)], hasMore: false, cursor: nil)
        let merged = first.merging(second)
        XCTAssertEqual(merged.blocks.count, 2)
        try await NeteasePageCache(directory: root).save(merged, scope: "42", key: "feed")
        let store = NeteaseHomeStore(directory: root)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertEqual(store.displayFeedBlocks.count, 1)
        XCTAssertEqual(store.displayFeedBlocks.first?.title, "根据《A》推荐")
        XCTAssertEqual(store.displayFeedBlocks.first?.resources.compactMap(\.song).map(\.id), [1])
    }

    func testNewSongEndpointSuppliesAccurateSectionAndRecommendationsOnlyFillMissingFeed() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 3)
        defer { network.invalidateAndCancel() }
        let song = NeteaseMusicSong(id: 1, title: "Feed Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 1)
        let mixed = NeteaseHomeFeed.Block(blockCode: "HOMEPAGE_BLOCK_NEW_ALBUM_NEW_SONG",
            uiElement: .init(mainTitle: nil, subTitle: .init(title: "新歌新碟"), image: nil),
            creatives: [.init(creativeId: "mixed", creativeType: nil, uiElement: nil, resources: [.init(song: song), .init(type: "album", id: 2, title: "Album", artist: "Artist", image: nil)])])
        let feed = NeteaseHomeFeed(blocks: [mixed, feedBlock("HOMEPAGE_BLOCK_PLAYLIST_RCMD", id: 4)], hasMore: false, cursor: nil)
        struct Response: Encodable { let code = 200; let data: NeteaseHomeFeed }
        let data = try JSONEncoder().encode(Response(data: feed))
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/homepage/block/page"] = data
            $0.responses["/eapi/v1/discovery/new/songs"] = songResponse([3], key: "data")
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        await store.refresh()
        let fresh = store.displayFeedBlocks.first { $0.category == .newSongs }
        XCTAssertEqual(fresh?.title, "新歌速递")
        XCTAssertEqual(fresh?.resources.compactMap(\.song).map(\.id), [3])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v1/discovery/new/songs"), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v1/discovery/recommend/resource"), 0)
    }

    func testQueuedHeartSongsReceiveArtworkEvenAfterPlaybackAdvances() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previousSongs = LocalLibrary.songLibrary.externalSongs
        defer {
            LocalLibrary.songLibrary.replaceExternalSongs(previousSongs)
            try? FileManager.default.removeItem(at: root)
        }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let remote = try XCTUnwrap(URL(string: "https://fixture.test/heart-cover"))
        let ids: [Int64] = [2, 3, 4]
        let details: [[String: Any]] = ids.map {
            ["id": $0, "name": "Heart", "ar": [], "al": ["name": "Album", "picUrl": remote.absoluteString], "dt": 1000]
        }
        let response = try JSONSerialization.data(withJSONObject: ["code": 200, "songs": details])
        let started = expectation(description: "Queued cover requested")
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/playmode/intelligence/list"] = songResponse(ids, key: "data")
            $0.responses["/eapi/v3/song/detail"] = response
            $0.responses[remote.path] = NeteaseArtworkTestFixture.png
            $0.blocked.insert(remote.path)
            $0.started = { if $0 == remote.path { started.fulfill() } }
        }
        let home = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)),
                                    directory: root, artworkCache: NeteaseArtworkCache(directory: root.appendingPathComponent("images"), session: network))
        let saved = try savedSession()
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, home: home)
        await account.restore()
        let seed = LibrarySongItem(id: "netease:42:1", title: "Seed", artist: "", album: "", albumArtist: "",
                                   trackNumber: 0, artwork: .missing)
        let player = NowPlayingModel(queue: [seed], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        player.restoreOnlineIdentity(ownerID: "42")
        let integration = HomeMusicIntegration(account: account, player: player)
        integration.connect()
        home.updateLikedSongs(playlistID: 12, songs: [], likedAt: [:], likedIDs: [1])
        let published = expectation(description: "Cover published to player")
        let publishArtwork = home.onArtworkChange
        home.onArtworkChange = { urls in
            publishArtwork?(urls)
            if urls.contains(remote) { published.fulfill() }
        }
        player.toggleAutomaticContinuation()
        await player.recommendationTask?.value
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(home.cachedSongs.first { $0.id == 2 }?.artworkURL, remote)
        XCTAssertNotNil(player.next?.artwork.loadID)
        player.select(1)
        HomePaginationProtocol.release(remote.path)
        await fulfillment(of: [published], timeout: 3)
        await integration.artworkPublishTask?.value
        let file = try XCTUnwrap(home.cachedArtworkURL(remote: remote))
        XCTAssertEqual(player.current.id, "netease:42:2")
        XCTAssertEqual(player.current.artworkURL, file)
        XCTAssertEqual(player.next?.artwork, .file(file))
        XCTAssertEqual(HomePaginationProtocol.count(remote.path), 1)
        try await account.logout()
    }

    func testHeartTrackRetriesFailedQueuePrefetchWhenItBecomesCurrent() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previousSongs = LocalLibrary.songLibrary.externalSongs
        let previousOwner = LocalLibrary.playbackAccountID
        let network = try paginationNetwork(count: 1)
        defer {
            network.invalidateAndCancel()
            LocalLibrary.songLibrary.replaceExternalSongs(previousSongs)
            LocalLibrary.playbackAccountID = previousOwner
            try? FileManager.default.removeItem(at: root)
        }
        let nextCover = URL(string: "https://fixture.test/heart-next")!
        let promotedCover = URL(string: "https://fixture.test/heart-promoted")!
        let ids: [Int64] = [2, 3, 4]
        let details: [[String: Any]] = ids.map { id in
            var album = ["name": "Album"]
            if id == 2 { album["picUrl"] = nextCover.absoluteString }
            if id == 4 { album["picUrl"] = promotedCover.absoluteString }
            return ["id": id, "name": "Heart", "ar": [], "al": album, "dt": 1000]
        }
        let detailResponse = try JSONSerialization.data(withJSONObject: ["code": 200, "songs": details])
        let prefetchStarted = expectation(description: "Queue prefetch is blocked")
        let nextReady = expectation(description: "Next track artwork loaded with the queue closed")
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/playmode/intelligence/list"] = songResponse(ids, key: "data")
            $0.responses["/eapi/v3/song/detail"] = detailResponse
            $0.responses[nextCover.path] = NeteaseArtworkTestFixture.png
            $0.responses[promotedCover.path] = Data("invalid image payload".utf8)
            $0.blocked.insert(promotedCover.path)
            $0.started = { if $0 == promotedCover.path { prefetchStarted.fulfill() } }
        }
        let home = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)),
                                    directory: root, artworkSession: network)
        let saved = try savedSession()
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, home: home)
        await account.restore()
        let seed = LibrarySongItem(id: "netease:42:1", title: "Seed", artist: "", album: "", albumArtist: "",
                                   trackNumber: 0, artwork: .missing)
        let player = NowPlayingModel(queue: [seed], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        player.restoreOnlineIdentity(ownerID: "42")
        let integration = HomeMusicIntegration(account: account, player: player)
        integration.connect()
        home.updateLikedSongs(playlistID: 12, songs: [], likedAt: [:], likedIDs: [1])
        let publishArtwork = home.onArtworkChange
        var promotedPublications = 0
        home.onArtworkChange = { urls in
            publishArtwork?(urls)
            if urls.contains(nextCover) { nextReady.fulfill() }
            if urls.contains(promotedCover) { promotedPublications += 1 }
        }
        player.toggleAutomaticContinuation()
        await player.recommendationTask?.value
        await fulfillment(of: [nextReady], timeout: 3)
        let index = try XCTUnwrap(player.queue.firstIndex { $0.id == "netease:42:4" })
        XCTAssertEqual(HomePaginationProtocol.count(promotedCover.path), 0)
        let identity = try XCTUnwrap(player.queue[index].artwork.loadID)
        let prefetch = try XCTUnwrap(integration.requestQueueArtwork(for: identity, foreground: false))
        await fulfillment(of: [prefetchStarted], timeout: 3)
        XCTAssertEqual(player.queue.count, 4)
        HomePaginationProtocol.release(promotedCover.path)
        await prefetch.value
        XCTAssertEqual(promotedPublications, 0)
        XCTAssertNil(home.cachedArtworkURL(remote: promotedCover))

        let promotedReady = expectation(description: "Current track retries and publishes valid artwork")
        home.onArtworkChange = { urls in
            publishArtwork?(urls)
            if urls.contains(promotedCover) { promotedReady.fulfill() }
        }
        HomePaginationProtocol.state.withLock {
            $0.started = { _ in }
            $0.responses[promotedCover.path] = NeteaseArtworkTestFixture.png
        }
        player.select(index)
        await fulfillment(of: [promotedReady], timeout: 3)
        await integration.artworkPublishTask?.value
        let file = try XCTUnwrap(home.cachedArtworkURL(remote: promotedCover))
        XCTAssertEqual(player.current.artworkURL, file)
        XCTAssertEqual(HomePaginationProtocol.count(promotedCover.path), 2)
        try await account.logout()
    }

    func testHeartModeSeedWithoutDatesReadsRealPlaylistOrder() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 3)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock { $0.responses["/eapi/playmode/intelligence/list"] = songResponse([2], key: "data") }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        XCTAssertFalse(store.canRequestHeartRecommendations)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertFalse(store.canRequestHeartRecommendations)
        store.updateLikedSongs(playlistID: 12, songs: [], likedAt: [:], likedIDs: [1, 2, 3])
        XCTAssertTrue(store.canRequestHeartRecommendations)
        let batch = try await store.heartRecommendations(seedID: 3)
        XCTAssertEqual(batch.map(\.id), [2])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 0)
        guard case .songs(let values) = try await store.performQuickAction(.heartMode) else {
            return XCTFail("Heart mode should return a song batch")
        }
        XCTAssertEqual(values.map(\.id), [2])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/playmode/intelligence/list"), 2)
    }

    func testHomeFeedNeverBuildsLocalLikedRecommendationSections() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 2)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/homepage/block/page"] = feedResponse("HOMEPAGE_BLOCK_MGC_PLAYLIST", id: 88)
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        store.updateLikedSongs(playlistID: 12, songs: [], likedAt: [1: Date()], likedIDs: [1])
        await store.refresh()
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v1/discovery/simiSong"), 0)
        XCTAssertFalse(store.displayFeedBlocks.contains { $0.category == .likedSongs })
    }

    func testQuickActionsReturnRealDestinationsAndOrderedSongBatches() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 3)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/toplist"] = Data(#"{"code":200,"list":[{"id":99,"name":"热歌榜"}]}"#.utf8)
            $0.responses["/eapi/homepage/block/page"] = feedResponse("HOMEPAGE_BLOCK_MGC_PLAYLIST", id: 88)
            $0.responses["/eapi/playmode/intelligence/list"] = Data(#"{"code":200,"data":[{"id":3},{"id":1}]}"#.utf8)
            $0.responses["/eapi/v1/radio/get"] = songResponse([2, 1], key: "data")
            $0.responses["/eapi/v1/discovery/simiSong"] = songResponse([3, 2], key: "songs")
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        let snapshot = NeteaseDailySnapshot(date: NeteaseHomeStore.day(), songs: [.init(id: 1, title: "Daily", artist: "Artist", album: "Album", artworkURL: nil, duration: 1)])
        try await NeteasePageCache(directory: root).save(snapshot, scope: "42", key: "daily:" + snapshot.date)
        await store.activate(try savedSession(), refresh: false)
        store.updateLikedSongs(playlistID: 12, songs: snapshot.songs, likedAt: [1: Date()], likedIDs: [1])
        if case .daily(let value) = try await store.performQuickAction(.dailySongs) { XCTAssertEqual(value.id, snapshot.id) }
        else { XCTFail("Daily action should open the saved snapshot") }
        if case .playlist(let value) = try await store.performQuickAction(.hotSongs) { XCTAssertEqual(value.id, 99) }
        else { XCTFail("Hot action should open the actual chart") }
        if case .playlist(let value) = try await store.performQuickAction(.privateRadar) { XCTAssertEqual(value.id, 88) }
        else { XCTFail("Radar action should open a feed playlist") }
        for (action, expected): (NeteaseHomeQuickAction, [Int64]) in [(.heartMode, [3, 1]), (.privateRoaming, [2, 1]), (.similarSongs, [3, 2])] {
            switch try await store.performQuickAction(action, currentSongID: 1) {
            case .songs(let values), .roaming(_, let values): XCTAssertEqual(values.map(\.id), expected)
            default: XCTFail("Playback action should return a batch")
            }
        }
        XCTAssertTrue(store.quickActionStates.isEmpty)
        await store.activate(nil, refresh: false)
    }

    func testQuickActionsExposeLoginAndMissingPrerequisitesWithoutPublishingSongs() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(nil, refresh: false)
        for action in NeteaseHomeQuickAction.allCases where action != .hotSongs {
            do { _ = try await store.performQuickAction(action); XCTFail("This action requires an account") }
            catch { XCTAssertEqual(error.localizedDescription, NeteaseHomeActionError.loginRequired.localizedDescription) }
        }
        await store.activate(try savedSession(), refresh: false)
        XCTAssertTrue(store.quickActionStates.isEmpty)
        for action in [NeteaseHomeQuickAction.heartMode, .similarSongs, .privateRadar, .hotSongs, .dailySongs] {
            do { _ = try await store.performQuickAction(action); XCTFail("Missing content should produce a useful error") }
            catch { XCTAssertNotNil(store.quickActionStates[action]) }
        }
        XCTAssertTrue(store.cachedSongs.isEmpty)
    }

    func testAccountSwitchCancelsQuickActionAndClearsLoadingState() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        let started = expectation(description: "Roaming request started")
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.responses[path] = songResponse([1], key: "data")
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let action = Task { try await store.performQuickAction(.privateRoaming) }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(store.quickActionStates[.privateRoaming], .loading)
        await store.activate(try savedSession(99), refresh: false)
        HomePaginationProtocol.release(path)
        do { _ = try await action.value; XCTFail("The prior account's action must cancel") }
        catch { XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled) }
        XCTAssertTrue(store.quickActionStates.isEmpty)
        XCTAssertTrue(store.cachedSongs.isEmpty)
    }

    func testQuickActionCanRetryWhileCancelledRequestIsStillFinishing() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        let started = expectation(description: "Roaming request started")
        HomePaginationProtocol.state.withLock {
            $0.responses[path] = songResponse([7], key: "data")
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: .init(transport: .init(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let first = Task { try await store.performQuickAction(.privateRoaming) }
        await fulfillment(of: [started], timeout: 3)

        first.cancel()
        let retrying = expectation(description: "Second action entered")
        let retry = Task {
            retrying.fulfill()
            return try await store.performQuickAction(.privateRoaming)
        }
        await fulfillment(of: [retrying], timeout: 3)
        HomePaginationProtocol.release(path)

        let firstResult = await first.result
        let retryResult = await retry.result
        await store.flush()
        guard case .failure(let error) = firstResult, error is CancellationError else {
            return XCTFail("The first action must cancel: \(firstResult)")
        }
        guard case .success(.roaming(_, let songs)) = retryResult else {
            return XCTFail("The retry must receive the prepared batch: \(retryResult)")
        }
        XCTAssertEqual(songs.map(\.id), [7])
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        XCTAssertNil(store.quickActionStates[.privateRoaming])
    }

    func testRoamingPrefetchAndTapShareBatchUntilPlaybackAcceptsIt() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 3)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        let started = expectation(description: "Home starts roaming prefetch")
        HomePaginationProtocol.state.withLock {
            $0.responses[path] = songResponse([2, 2, 1], key: "data")
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [started], timeout: 3)
        let action = Task { try await store.performQuickAction(.privateRoaming) }
        await Task.yield()
        HomePaginationProtocol.state.withLock { $0.started = { _ in } }
        HomePaginationProtocol.release(path)
        await refresh.value
        guard case .roaming(let firstID, let firstSongs) = try await action.value else { return XCTFail("Missing prepared batch") }
        XCTAssertEqual(firstSongs.map(\.id), [2, 1])
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/song/enhance/player/url/v1"), 0)
        await store.refresh(force: false)
        guard case .roaming(let retainedID, _) = try await store.performQuickAction(.privateRoaming) else { return XCTFail("Missing retained batch") }
        XCTAssertEqual(retainedID, firstID)
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        store.consumeRoamingBatch(id: firstID)
        HomePaginationProtocol.state.withLock { $0.responses[path] = songResponse([3], key: "data") }
        guard case .roaming(let nextID, let nextSongs) = try await store.performQuickAction(.privateRoaming) else { return XCTFail("Missing next batch") }
        XCTAssertNotEqual(nextID, firstID)
        XCTAssertEqual(nextSongs.map(\.id), [3])
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        store.consumeRoamingBatch(id: firstID)
        guard case .roaming(let stillPrepared, _) = try await store.performQuickAction(.privateRoaming) else { return XCTFail("Missing current batch") }
        XCTAssertEqual(stillPrepared, nextID)
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        await store.activate(nil, refresh: false)
    }

    func testNextRoamingSongsLeavesThePreparedBatchAndCardStateAlone() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        HomePaginationProtocol.state.withLock { $0.responses[path] = songResponse([1], key: "data") }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        guard case .roaming(let preparedID, let prepared) = try await store.performQuickAction(.privateRoaming) else {
            return XCTFail("Missing prepared batch")
        }
        XCTAssertEqual(prepared.map(\.id), [1])
        HomePaginationProtocol.state.withLock { $0.responses[path] = songResponse([4], key: "data") }
        let more = try await store.nextRoamingSongs()
        XCTAssertEqual(more.map(\.id), [4])
        XCTAssertNil(store.quickActionStates[.privateRoaming])
        guard case .roaming(let retainedID, let retained) = try await store.performQuickAction(.privateRoaming) else {
            return XCTFail("Continuation replaced the prepared batch")
        }
        XCTAssertEqual(retainedID, preparedID)
        XCTAssertEqual(retained.map(\.id), [1])
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        store.consumeRoamingBatch(id: preparedID)
        HomePaginationProtocol.state.withLock { $0.responses[path] = songResponse([5], key: "data") }
        guard case .roaming(_, let next) = try await store.performQuickAction(.privateRoaming) else {
            return XCTFail("Missing the batch after playback")
        }
        XCTAssertEqual(next.map(\.id), [5])
        XCTAssertEqual(HomePaginationProtocol.count(path), 3)
        await store.activate(nil, refresh: false)
    }

    func testShortcutCoversRestoreExactFirstSongWithoutUsingOfficialOrLaterCover() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pages = NeteasePageCache(directory: root)
        let official = URL(string: "https://fixture.test/official")!
        let firstCover = URL(string: "https://fixture.test/first")!
        let laterCover = URL(string: "https://fixture.test/later")!
        let hot = NeteaseHomeFeed.Block(blockCode: "NEOMUSIC_CHARTS", uiElement: nil, creatives: [
            .init(creativeId: "charts", creativeType: nil, uiElement: nil, resources: [
                .init(type: "list", id: 99, title: "热歌榜", artist: "", image: official.absoluteString)])])
        let radar = NeteaseHomeFeed.Block(blockCode: "HOMEPAGE_BLOCK_MGC_PLAYLIST", uiElement: nil, creatives: [
            .init(creativeId: "radar", creativeType: nil, uiElement: nil, resources: [
                .init(type: "list", id: 88, title: "Radar", artist: "", image: official.absoluteString)])])
        let first = NeteaseMusicSong(id: 2, title: "First", artist: "Artist", album: "Album", artworkURL: firstCover, duration: 1)
        let later = NeteaseMusicSong(id: 1, title: "Later", artist: "Artist", album: "Album", artworkURL: laterCover, duration: 1)
        let hotDetail = NeteasePlaylistDetail(playlist: .init(id: 99, title: "热歌榜", creator: "", creatorID: 0, artworkURL: official, trackCount: 2, isFavorites: false),
            songs: [later, first], addedTimes: [:], trackIDs: [2, 1], loadedTrackCount: 2)
        let radarDetail = NeteasePlaylistDetail(playlist: .init(id: 88, title: "Radar", creator: "", creatorID: 0, artworkURL: official, trackCount: 2, isFavorites: false),
            songs: [later], addedTimes: [:], trackIDs: [3, 1], loadedTrackCount: 2)
        let daily = NeteaseDailySnapshot(date: NeteaseHomeStore.day(), songs: [
            .init(id: 3, title: "No cover", artist: "", album: "", artworkURL: nil, duration: 1), later])
        try await pages.save(hot, scope: "42", key: "home-charts")
        try await pages.save(NeteaseHomeFeed(blocks: [radar], hasMore: false, cursor: nil), scope: "42", key: "feed")
        try await pages.save(hotDetail, scope: "42", key: "playlist:99")
        try await pages.save(radarDetail, scope: "42", key: "playlist:88")
        try await pages.save(daily, scope: "42", key: "daily:" + daily.date)
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/v1/radio/get"] = Data(#"{"code":200,"data":[{"id":3,"name":"First","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":1000},{"id":1,"name":"Later","ar":[{"name":"Artist"}],"al":{"name":"Album","picUrl":"https://fixture.test/later"},"dt":1000}]}"#.utf8)
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root, artworkSession: network)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertEqual(store.quickActionArtwork(.hotSongs), firstCover)
        XCTAssertNil(store.quickActionArtwork(.privateRadar))
        XCTAssertNil(store.quickActionArtwork(.dailySongs))
        _ = try await store.performQuickAction(.privateRoaming)
        XCTAssertNil(store.quickActionArtwork(.privateRoaming))
        if case .playlist(let playlist) = try await store.performQuickAction(.hotSongs) { XCTAssertEqual(playlist.id, 99) }
        else { XCTFail("Hot route changed") }
        if case .playlist(let playlist) = try await store.performQuickAction(.privateRadar) { XCTAssertEqual(playlist.id, 88) }
        else { XCTFail("Radar route changed") }
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 0)
        await store.activate(try savedSession(99), refresh: false)
        XCTAssertNil(store.quickActionArtwork(.hotSongs))
        XCTAssertNil(store.quickActionArtwork(.privateRadar))
    }

    func testShortcutCoverPrefetchLoadsOneOrderedSongAndDetailStillOpensFullFirstPage() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v6/playlist/detail", cover = URL(string: "https://fixture.test/first-track")!
        let ids = [2, 1] + Array(3...205)
        let response: [String: Any] = ["code": 200, "playlist": [
            "id": 12, "name": "热歌榜", "coverImgUrl": "https://fixture.test/official", "creator": ["userId": 42, "nickname": "Test"],
            "trackCount": ids.count, "trackIds": ids.map { ["id": $0] }, "tracks": [
                ["id": 1, "name": "Later", "ar": [["name": "Artist"]], "al": ["name": "Album", "picUrl": "https://fixture.test/later"], "dt": 1000],
                ["id": 2, "name": "First", "ar": [["name": "Artist"]], "al": ["name": "Album", "picUrl": cover.absoluteString], "dt": 1000]]]]
        let data = try JSONSerialization.data(withJSONObject: response)
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/toplist"] = Data(#"{"code":200,"list":[{"id":12,"name":"热歌榜","coverImgUrl":"https://fixture.test/official"}]}"#.utf8)
            $0.responses[path] = data
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root, artworkSession: network)
        await store.activate(try savedSession())
        XCTAssertEqual(store.quickActionArtwork(.hotSongs), cover)
        XCTAssertEqual(store.cachedDetail(id: 12)?.songs.map(\.id), [2])
        XCTAssertEqual(store.cachedDetail(id: 12)?.nextOffset, 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 0)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/song/enhance/player/url/v1"), 0)
        let detail = try await store.detail(id: 12)
        XCTAssertEqual(detail.songs.map(\.id), Array(ids.prefix(100)).map(Int64.init))
        XCTAssertEqual(detail.nextOffset, 100)
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 1)
        await store.refresh()
        XCTAssertEqual(store.cachedDetail(id: 12)?.nextOffset, 100)
        XCTAssertEqual(store.cachedDetail(id: 12)?.songs.map(\.id), detail.songs.map(\.id))
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 1)
        _ = HomePaginationProtocol.state.withLock { $0.failures.insert(path) }
        await store.refresh()
        XCTAssertEqual(store.quickActionArtwork(.hotSongs), cover)
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/toplist"] = Data(#"{"code":200,"list":[{"id":13,"name":"热歌榜","coverImgUrl":"https://fixture.test/new-official"}]}"#.utf8)
        }
        await store.refresh()
        XCTAssertNil(store.quickActionArtwork(.hotSongs))
        await store.activate(nil, refresh: false)
    }

    func testAccountSwitchCancelsShortcutFirstTrackPrefetch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 2)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v6/playlist/detail"
        let started = expectation(description: "First track request started")
        let stopped = expectation(description: "First track request cancelled")
        HomePaginationProtocol.state.withLock {
            $0.responses["/eapi/toplist"] = Data(#"{"code":200,"list":[{"id":12,"name":"热歌榜"}]}"#.utf8)
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [started], timeout: 3)
        await store.activate(try savedSession(99), refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        await refresh.value
        HomePaginationProtocol.release(path)
        XCTAssertNil(store.cachedDetail(id: 12))
        XCTAssertNil(store.quickActionArtwork(.hotSongs))
    }

    func testRoamingRefreshFailureAndCacheRestorePreserveRealCoverAndBatch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get", cover = URL(string: "https://fixture.test/roaming-cover")!
        HomePaginationProtocol.state.withLock {
            $0.responses[path] = Data(#"{"code":200,"data":[{"id":1,"name":"First","ar":[{"name":"Artist"}],"al":{"name":"Album","picUrl":"https://fixture.test/roaming-cover"},"dt":1000}]}"#.utf8)
        }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: network))
        let store = NeteaseHomeStore(client: client, directory: root, artworkSession: network)
        await store.activate(try savedSession())
        guard case .roaming(let originalID, _) = try await store.performQuickAction(.privateRoaming) else { return XCTFail("Missing batch") }
        XCTAssertEqual(store.quickActionArtwork(.privateRoaming), cover)
        _ = HomePaginationProtocol.state.withLock { $0.failures.insert(path) }
        await store.refresh()
        XCTAssertNotNil(store.quickActionStates[.privateRoaming])
        XCTAssertEqual(store.quickActionArtwork(.privateRoaming), cover)
        guard case .roaming(let retainedID, _) = try await store.performQuickAction(.privateRoaming) else { return XCTFail("Missing retained batch") }
        XCTAssertEqual(retainedID, originalID)
        await store.flush()
        let restored = NeteaseHomeStore(client: client, directory: root, artworkSession: network)
        await restored.activate(try savedSession(), refresh: false)
        XCTAssertEqual(restored.quickActionArtwork(.privateRoaming), cover)
        guard case .roaming(let cachedID, _) = try await restored.performQuickAction(.privateRoaming) else { return XCTFail("Missing cached batch") }
        XCTAssertEqual(cachedID, originalID)
        restored.consumeRoamingBatch(id: cachedID)
        await restored.flush()
        await restored.activate(try savedSession(99), refresh: false)
        XCTAssertNil(restored.quickActionArtwork(.privateRoaming))
        XCTAssertTrue(restored.cachedSongs.isEmpty)
        await restored.activate(try savedSession(), refresh: false)
        XCTAssertEqual(restored.quickActionArtwork(.privateRoaming), cover)
        _ = HomePaginationProtocol.state.withLock { $0.failures.remove(path) }
        guard case .roaming(let renewedID, _) = try await restored.performQuickAction(.privateRoaming) else { return XCTFail("Missing renewed batch") }
        XCTAssertNotEqual(renewedID, originalID)
        await store.activate(nil, refresh: false)
        await restored.activate(nil, refresh: false)
    }

    func testAccountSwitchCancelsHomeRoamingPrefetchAndRejectsLateResponse() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let path = "/eapi/v1/radio/get"
        let started = expectation(description: "Roaming prefetch started")
        let stopped = expectation(description: "Roaming prefetch cancelled")
        HomePaginationProtocol.state.withLock {
            $0.responses[path] = songResponse([1], key: "data")
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [started], timeout: 3)
        await store.activate(try savedSession(99), refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        await refresh.value
        HomePaginationProtocol.release(path)
        XCTAssertEqual(store.userID, 99)
        XCTAssertNil(store.quickActionArtwork(.privateRoaming))
        XCTAssertTrue(store.quickActionStates.isEmpty)
        XCTAssertTrue(store.cachedSongs.isEmpty)
    }

    func testFeedArtworkUsesHTTPSForHTTPResourceImagesAndCacheRoundTrip() throws {
        let data = Data(#"{"resourceType":"list","resourceId":"7","uiElement":{"image":{"imageUrl":"http://p1.music.126.net/example.jpg"}}}"#.utf8)
        let resource = try JSONDecoder().decode(NeteaseHomeFeed.Resource.self, from: data)
        XCTAssertEqual(resource.artworkURL?.absoluteString, "https://p1.music.126.net/example.jpg")
        let restored = try JSONDecoder().decode(NeteaseHomeFeed.Resource.self, from: JSONEncoder().encode(resource))
        XCTAssertEqual(restored.artworkURL?.absoluteString, "https://p1.music.126.net/example.jpg")
    }

    func testFeedSongUsesHomepageMetadataFieldNames() throws {
        let data = Data(#"{"resourceType":"song","resourceId":"7","resourceExtInfo":{"songData":{"id":7,"name":"Song","artists":[{"id":8,"name":"Artist"}],"album":{"id":9,"name":"Album","picUrl":"https://example.com/cover.jpg"},"duration":120000}}}"#.utf8)
        let resource = try JSONDecoder().decode(NeteaseHomeFeed.Resource.self, from: data)
        XCTAssertEqual(resource.song?.id, 7)
        XCTAssertEqual(resource.song?.artist, "Artist")
        XCTAssertEqual(resource.song?.duration, 120)
        XCTAssertEqual(resource.song?.albumID, 9)
        XCTAssertEqual(try JSONDecoder().decode(NeteaseHomeFeed.Resource.self, from: JSONEncoder().encode(resource)), resource)
    }

    func testFeedResourceIdentityRoundTripAndPageOrdering() throws {
        let data = Data(#"{"blocks":[{"blockCode":"HOMEPAGE_BLOCK_MGC_PLAYLIST","uiElement":{"subTitle":{"title":"用户的雷达歌单"}},"creatives":[{"creativeId":"first","resources":[{"resourceId":12,"resourceType":"list","uiElement":{"mainTitle":{"title":"雷达"}}},{"resourceId":"12","resourceType":"list"},{"resourceId":"12","resourceType":"album"},{"resourceId":"7","resourceType":"podcast"},{"resourceId":"0","resourceType":"song"}]}]}],"hasMore":true,"cursor":"next"}"#.utf8)
        let feed = try JSONDecoder().decode(NeteaseHomeFeed.self, from: data)
        XCTAssertEqual(feed.blocks.first?.title, "用户的雷达歌单")
        XCTAssertEqual(feed.blocks.first?.resources.map(\.id), ["list/12", "album/12"])
        XCTAssertEqual(try JSONDecoder().decode(NeteaseHomeFeed.self, from: JSONEncoder().encode(feed)), feed)
        XCTAssertEqual(feed.merging(feed).blocks.count, 1)
        XCTAssertEqual(feed.merging(feed).cursor, "next")
    }

    func testFeedCacheIsAccountIsolatedAndRefreshFailureKeepsContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = NeteaseHomeFeed(blocks: [.init(blockCode: "HOMEPAGE_BLOCK_MGC_PLAYLIST", uiElement: nil, creatives: nil)], hasMore: false, cursor: nil)
        let pages = NeteasePageCache(directory: root)
        try await pages.save(feed, scope: "42", key: "feed")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeFailureProtocol.self]
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: URLSession(configuration: config))), directory: root)
        await store.activate(.init(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test")), refresh: false)
        XCTAssertEqual(store.feed, feed)
        await store.refresh()
        XCTAssertEqual(store.feed, feed)
        XCTAssertNotNil(store.feedError)
        await store.activate(nil, refresh: false)
        XCTAssertNil(store.feed)
        XCTAssertNil(store.feedError)
    }

    func testAnonymousRequestOmitsLoginCookie() throws {
        let request = try NeteaseAccountClient().makeRequest(credential: nil, path: "/api/personalized/playlist")
        XCTAssertFalse(request.value(forHTTPHeaderField: "Cookie")?.contains("MUSIC_U") == true)
    }
    func testDailyArchiveRejectsInvalidKeysAndMismatchedIdentity() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseHomeStore(directory: root)
        let pages = NeteasePageCache(directory: root)
        let snapshot = NeteaseDailySnapshot(date: "2024-02-29", songs: [])
        let otherID = UUID().uuidString
        for key in ["invalid", "2024-02-30", otherID, "2024-03-01"] {
            try await pages.save(snapshot, scope: "42", key: "daily:" + key)
        }
        try await pages.save(snapshot, scope: "42", key: "daily:" + snapshot.date)
        await store.activate(try savedSession(), refresh: false)
        var publications = 0
        store.onChange = { publications += 1 }
        for key in ["invalid", "2024-02-30", otherID, "2024-03-01"] {
            let result = try await store.loadDailySnapshot(id: key)
            XCTAssertNil(result)
        }
        XCTAssertEqual(publications, 0)
        let result = try await store.loadDailySnapshot(id: snapshot.date)
        XCTAssertEqual(result?.id, snapshot.id)
    }

    func testDailyShortcutRejectsYesterdayAfterFailedRefreshButHistoryStillOpens() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let yesterday = Date(timeIntervalSince1970: 1_700_000_000)
        var now = yesterday
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeFailureProtocol.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        let yesterdayArtwork = try XCTUnwrap(URL(string: "https://fixture.test/yesterday.jpg"))
        let song = NeteaseMusicSong(id: 1, title: "Yesterday", artist: "", album: "", artworkURL: yesterdayArtwork, duration: 1)
        let snapshot = NeteaseDailySnapshot(date: NeteaseHomeStore.day(yesterday), songs: [song])
        try await NeteasePageCache(directory: root).save(snapshot, scope: "42", key: "daily:" + snapshot.date)
        let store = NeteaseHomeStore(client: .init(transport: .init(session: network)), directory: root, now: { now })
        await store.activate(try savedSession(), refresh: false)
        guard case .daily(let current) = try await store.performQuickAction(.dailySongs) else { return XCTFail() }
        XCTAssertEqual(current.id, snapshot.id)
        XCTAssertEqual(store.quickActionArtwork(.dailySongs), yesterdayArtwork)
        XCTAssertNotNil(store.dailyArtworkExpiresAt)
        now = yesterday.addingTimeInterval(86_400)
        XCTAssertNil(store.quickActionArtwork(.dailySongs))
        XCTAssertNil(store.dailyArtworkExpiresAt)
        do { _ = try await store.performQuickAction(.dailySongs); XCTFail("Yesterday published as today") }
        catch { XCTAssertNotNil(store.dailyError) }
        XCTAssertNil(store.quickActionArtwork(.dailySongs))
        let historical = try await store.loadDailySnapshot(id: snapshot.id)
        XCTAssertEqual(historical?.id, snapshot.id)
        XCTAssertEqual(historical?.songs.first?.artworkURL, yesterdayArtwork)
    }

    func testReplacingNativeNewSongsSectionFetchesSupplementOnce() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock { $0.responses["/eapi/v1/discovery/new/songs"] = songResponse([7], key: "data") }
        let cached = NeteaseHomeFeed(blocks: [feedBlock("NEOMUSIC_NEW_SONGS", id: 1)], hasMore: false, cursor: nil)
        try await NeteasePageCache(directory: root).save(cached, scope: "42", key: "feed")
        let store = NeteaseHomeStore(client: .init(transport: .init(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertTrue(store.feed?.blocks.contains(where: { $0.category == .newSongs && $0.hasDisplayableResources }) == true)
        await store.refresh()
        XCTAssertEqual(store.newSongs?.resources.compactMap(\.song).map(\.id), [7])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v1/discovery/new/songs"), 1)
    }

    func testCacheIsolationAndDailyHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Public", creator: "", creatorID: 0, artworkURL: nil, trackCount: 0, isFavorites: false)
        let pageCache = NeteasePageCache(directory: root)
        try await pageCache.save([playlist], scope: "public", key: "recommendations")
        let date = "2026-11-01"
        let historyDir = root.appendingPathComponent("DailyHistory/42", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(NeteaseDailySnapshot(date: date, songs: [])).write(to: historyDir.appendingPathComponent("\(date).json"))
        let store = NeteaseHomeStore(directory: root)
        await store.activate(nil, refresh: false)
        XCTAssertEqual(store.recommendations.map(\.id), [12])
        let session = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test"))
        await store.activate(session, refresh: false)
        XCTAssertTrue(store.recommendations.isEmpty)
        XCTAssertNil(store.dailySnapshot(date: date))
        let historical = try await store.loadDailySnapshot(id: date)
        XCTAssertEqual(historical?.date, date)
        await store.activate(nil, refresh: false)
        XCTAssertEqual(store.recommendations.map(\.id), [12])
        XCTAssertNil(store.dailySnapshot(date: date))
        XCTAssertNil(store.daily)
    }
    func testMovingHomePageCachePreservesTheAccountDailyArchive() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let support = root.appending(path: "Application Support/NeteaseHome", directoryHint: .isDirectory)
        let caches = root.appending(path: "Caches/NeteaseHome", directoryHint: .isDirectory)
        let snapshot = NeteaseDailySnapshot(date: "2026-11-01", songs: [])
        let archive = support.appending(path: "DailyHistory/42/\(snapshot.id).json")
        try AtomicJSONStore.write(snapshot, to: archive)
        let previousCache = NeteasePageCache(directory: support)
        try await previousCache.save(snapshot, scope: "42", key: "daily:" + snapshot.id)

        let home = NeteaseHomeStore(directory: support, cacheDirectory: caches)
        await home.activate(try savedSession(), refresh: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: support.appending(path: "content.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: caches.appending(path: "content.sqlite").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        let restored = try await home.loadDailySnapshot(id: snapshot.id)
        XCTAssertEqual(restored?.date, snapshot.date)
        await home.flush()
        await home.activate(try savedSession(99), refresh: false)
        let otherAccount = try await home.loadDailySnapshot(id: snapshot.id)
        XCTAssertNil(otherAccount)
    }

    func testCachedDetailsRemainReadableButRefreshFailureThrows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = NeteaseMusicSong(id: 9, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 10)
        let playlist = NeteaseMusicPlaylist(id: 12, title: "List", creator: "", creatorID: 42, artworkURL: nil, trackCount: 1, isFavorites: false)
        let detail = NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:])
        let first = NeteaseDailySnapshot(date: "2026-11-03", songs: [song])
        let second = NeteaseDailySnapshot(date: first.date, songs: [])
        let pageCache = NeteasePageCache(directory: root)
        try await pageCache.save(first, scope: "42", key: "daily:\(first.id)")
        try await pageCache.save(second, scope: "42", key: "daily:\(second.id)")
        try await pageCache.save(second, scope: "42", key: "daily:\(first.date)")
        try await pageCache.save(detail, scope: "42", key: "playlist:12")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeFailureProtocol.self]
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: URLSession(configuration: config))), directory: root)
        await store.activate(.init(profile: .init(userID: 42, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test")), refresh: false)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertNil(store.cachedDetail(id: 12))
        let historical = try await store.loadDailySnapshot(id: first.id)
        let latest = try await store.loadDailySnapshot(id: first.date)
        XCTAssertEqual(store.cachedSongs.map(\.id), [9])
        XCTAssertEqual(historical?.songs.map(\.id), [9])
        XCTAssertEqual(latest?.id, second.id)
        do { _ = try await store.detail(id: 12); XCTFail("Refresh failure must reach the retry UI") }
        catch { XCTAssertEqual(store.cachedDetail(id: 12)?.songs.map(\.id), [9]) }
        await store.activate(nil, refresh: false)
        XCTAssertTrue(store.cachedSongs.isEmpty)
    }

    func testStartupRestoresOnlySummaryAndTodayThenLoadsRequestedCachedPages() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Saved", creator: "Creator", creatorID: 42, artworkURL: nil, trackCount: 1, isFavorites: false)
        func song(_ id: Int64) -> NeteaseMusicSong {
            .init(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 10)
        }
        let today = NeteaseDailySnapshot(date: NeteaseHomeStore.day(), songs: [song(1)])
        let historical = NeteaseDailySnapshot(date: "2026-10-01", songs: [song(2)])
        let detail = NeteasePlaylistDetail(playlist: playlist, songs: [song(3)], addedTimes: [:])
        let pages = NeteasePageCache(directory: root)
        try await pages.save([playlist], scope: "42", key: "recommendations")
        try await pages.save(today, scope: "42", key: "daily:" + today.date)
        try await pages.save(historical, scope: "42", key: "daily:" + historical.id)
        try await pages.save(detail, scope: "42", key: "playlist:12")
        try await pages.save(detail, scope: "42", key: "playlist:99")
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertEqual(store.recommendations, [playlist])
        XCTAssertEqual(store.daily?.id, today.id)
        XCTAssertEqual(store.cachedSongs.map(\.id), [1])
        XCTAssertNil(store.dailySnapshot(id: historical.id))
        XCTAssertNil(store.cachedDetail(id: 12))
        let completed = try await store.completeDetail(id: 12)
        XCTAssertEqual(completed.songs.map(\.id), [3])
        XCTAssertEqual(store.cachedSongs.map(\.id), [1, 3])
        XCTAssertNil(store.cachedDetail(id: 99))
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 0)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 0)
        let loadedHistory = try await store.loadDailySnapshot(id: historical.id)
        XCTAssertEqual(loadedHistory?.id, historical.id)
        XCTAssertEqual(store.cachedSongs.map(\.id), [1, 2, 3])
        await store.activate(try savedSession(99), refresh: false)
        let otherPlaylist = try await store.restoreCachedDetail(id: 12)
        let otherHistory = try await store.loadDailySnapshot(id: historical.id)
        XCTAssertNil(otherPlaylist)
        XCTAssertNil(otherHistory)
        XCTAssertTrue(store.cachedSongs.isEmpty)
        await store.activate(nil, refresh: false)
    }

    func testCancelledLazyCacheReadDoesNotPublishItsPage() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Saved", creator: "Creator", creatorID: 42, artworkURL: nil, trackCount: 0, isFavorites: false)
        let detail = NeteasePlaylistDetail(playlist: playlist, songs: [], addedTimes: [:])
        try await NeteasePageCache(directory: root).save(detail, scope: "42", key: "playlist:12")
        let store = NeteaseHomeStore(directory: root)
        await store.activate(try savedSession(), refresh: false)
        let cancelled = Task { try await store.restoreCachedDetail(id: 12) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Cancelled consumer must not publish a page") }
        catch is CancellationError { }
        XCTAssertNil(store.cachedDetail(id: 12))
        let active = try await store.restoreCachedDetail(id: 12)
        XCTAssertEqual(active?.playlist.id, 12)
        await store.activate(nil, refresh: false)
    }

    func testCancelledHomeCacheRestorationRemainsRetryableForSameAccount() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Saved", creator: "Creator", creatorID: 42,
                                           artworkURL: nil, trackCount: 0, isFavorites: false)
        let feed = NeteaseHomeFeed(blocks: [feedBlock("HOMEPAGE_BLOCK_TOPLIST", id: 21)], hasMore: false, cursor: nil)
        let pageCache = NeteasePageCache(directory: root)
        try await pageCache.save([playlist], scope: "42", key: "recommendations")
        try await pageCache.save(feed, scope: "42", key: "feed")

        let store = NeteaseHomeStore(directory: root)
        store.onChange = { [weak store] in
            guard let store else { return }
            store.onChange = nil
            withObservationTracking { _ = store.feed } onChange: {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let session = try savedSession()
        let activation = Task { await store.activate(session, refresh: false) }
        await activation.value
        XCTAssertTrue(activation.isCancelled)
        XCTAssertFalse(store.isReady)

        await store.activate(session, refresh: false)
        XCTAssertTrue(store.isReady)
        XCTAssertEqual(store.recommendations.map(\.id), [playlist.id])
        XCTAssertEqual(store.feed, feed)
    }

    func testOlderQueueMetadataRecoveryReturnsOnlyRequestedSongsWithoutHydratingPages() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func song(_ id: Int64) -> NeteaseMusicSong {
            .init(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 10)
        }
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Saved", creator: "Creator", creatorID: 42, artworkURL: nil, trackCount: 2, isFavorites: false)
        let pages = NeteasePageCache(directory: root)
        try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song(7), song(70)], addedTimes: [:]), scope: "42", key: "playlist:12")
        try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song(8), song(80)], addedTimes: [:]), scope: "42", key: "playlist:13")
        let history = root.appendingPathComponent("DailyHistory/42", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let archived = NeteaseDailySnapshot(date: "2026-10-01", songs: [song(9), song(90)])
        try JSONEncoder().encode(archived).write(to: history.appendingPathComponent("\(archived.id).json"))
        let store = NeteaseHomeStore(directory: root)
        await store.activate(try savedSession(), refresh: false)
        let recovered = await store.restoreCachedSongs(ids: [7, 8, 9])
        XCTAssertEqual(recovered.map(\.id).sorted(), [7, 8, 9])
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertNil(store.cachedDetail(id: 12))
        XCTAssertNil(store.cachedDetail(id: 13))
        XCTAssertNil(store.dailySnapshot(id: archived.id))
        await store.activate(try savedSession(99), refresh: false)
        let otherOwner = await store.restoreCachedSongs(ids: [7, 8, 9])
        XCTAssertTrue(otherOwner.isEmpty)
        await store.activate(nil, refresh: false)
    }

    func testCachedQueueMetadataStopsReadingAfterMatchesAndKeepsSourcePrecedence() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func song(_ id: Int64, _ title: String) -> NeteaseMusicSong {
            .init(id: id, title: title, artist: "Artist", album: "Album", artworkURL: nil, duration: 10)
        }
        let scope = "42"
        let pages = NeteasePageCache(directory: root)
        let playlist = NeteaseMusicPlaylist(id: 12, title: "Saved", creator: "Creator", creatorID: 42,
                                           artworkURL: nil, trackCount: 1, isFavorites: false)
        try await pages.save("Invalid playlist", scope: scope, key: "playlist:0")
        try await pages.save(NeteasePlaylistDetail(playlist: playlist,
            songs: [song(7, "From playlist"), song(7, "Repeated")], addedTimes: [:]), scope: scope, key: "playlist:12")
        let laterPlaylist = NeteaseMusicPlaylist(id: 13, title: "Also saved", creator: "Creator", creatorID: 42,
                                                artworkURL: nil, trackCount: 1, isFavorites: false)
        try await pages.save(NeteasePlaylistDetail(playlist: laterPlaylist,
            songs: [song(7, "From another playlist")], addedTimes: [:]), scope: scope, key: "playlist:13")
        try await pages.save("Later playlist", scope: scope, key: "playlist:99")
        try await pages.save(NeteaseDailySnapshot(date: "2024-02-03", songs: [song(8, "Wrong day")]),
                             scope: scope, key: "daily:2024-02-01")
        try await pages.save("Invalid daily page", scope: scope, key: "daily:2024-02-02")
        try await pages.save(NeteaseDailySnapshot(date: "2024-02-03", songs: [song(7, "From both"), song(8, "From daily")]),
                             scope: scope, key: "daily:2024-02-03")
        try await pages.save("Later daily page", scope: scope, key: "daily:2024-02-04")

        let store = NeteaseHomeStore(directory: root, now: { Date(timeIntervalSince1970: 0) })
        await store.activate(try savedSession(), refresh: false)
        let playlistSongs = await store.restoreCachedSongs(ids: [7])
        let visitedPlaylist = try await pages.load(String.self, scope: scope, key: "playlist:0")
        let unvisitedPlaylist = try await pages.load(String.self, scope: scope, key: "playlist:99")
        XCTAssertEqual(playlistSongs.map(\.title), ["From playlist"])
        XCTAssertNil(visitedPlaylist)
        XCTAssertEqual(unvisitedPlaylist, "Later playlist")

        let recovered = await store.restoreCachedSongs(ids: [7, 8])
        let visitedDaily = try await pages.load(String.self, scope: scope, key: "daily:2024-02-02")
        let unvisitedDaily = try await pages.load(String.self, scope: scope, key: "daily:2024-02-04")
        XCTAssertEqual(recovered.map(\.title), ["From playlist", "From daily"])
        XCTAssertNil(visitedDaily)
        XCTAssertEqual(unvisitedDaily, "Later daily page")

        let cancelled = Task { await store.restoreCachedSongs(ids: [7, 8]) }
        cancelled.cancel()
        let cancelledSongs = await cancelled.value
        XCTAssertTrue(cancelledSongs.isEmpty)
        await store.activate(nil, refresh: false)
    }

    func testLibraryPlaylistRestoresItsFirstSongCoverBeforeHomeActivation() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let remote = URL(string: "https://fixture.test/first-cover")!
        HomePaginationProtocol.state.withLock { $0.responses[remote.path] = NeteaseArtworkTestFixture.png }
        let pages = NeteasePageCache(directory: root.appendingPathComponent("home"))
        let playlist = NeteaseMusicPlaylist(id: 12, title: "List", creator: "Other", creatorID: 99,
            artworkURL: nil, trackCount: 1, isFavorites: false)
        let song = NeteaseMusicSong(id: 1, title: "Song", artist: "Artist", album: "Album", artworkURL: remote, duration: 10)
        try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:]), scope: "42", key: "playlist:12")
        let artistDirectory = root.appendingPathComponent("artists")
        let images = NeteaseArtworkCache(directory: artistDirectory.appendingPathComponent("Artwork"), session: network)
        let store = NeteaseHomeStore(directory: root.appendingPathComponent("home"), artworkCache: images)
        let music = NeteaseMusicStore(directory: root.appendingPathComponent("music"), artworkCache: images)
        let saved = try savedSession()
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: music, home: store)
        await account.restoreCachedContent()
        let runtime = AppRuntime(account: account)
        let libraryKey = DeferredArtworkKey(domain: .libraryPlaylist, session: music.sessionRevision, playlistID: 12)
        XCTAssertNil(store.userID)
        let missing = await runtime.resolveArtworkFile(for: libraryKey.rawValue, cachedOnly: true)
        XCTAssertNil(missing)
        XCTAssertEqual(HomePaginationProtocol.count(remote.path), 0)
        let seedCache = NeteaseArtworkCache(directory: artistDirectory.appendingPathComponent("Artwork"), session: network)
        let seeded = try await seedCache.imageURL(for: remote, scope: "42")
        let cover = Artwork.deferred(id: libraryKey.rawValue, placeholder: .playlist)
        await LocalArtworkImages.prepareFirstShelf([cover], timeout: .seconds(5)) {
            await runtime.resolveArtworkFile(for: $0, cachedOnly: true)
        }
        XCTAssertEqual(cover.resolvedFileURL, seeded)
        XCTAssertNotNil(LocalArtworkImages.cachedResolved(libraryKey.rawValue, pixels: 512))
        XCTAssertNil(store.userID)
        await account.restoreHomeCachedContent()
        let active = await runtime.resolveArtworkFile(for: libraryKey.rawValue, cachedOnly: true)
        XCTAssertEqual(active, seeded)
        XCTAssertEqual(HomePaginationProtocol.count(remote.path), 1)
        try await account.logout()
        let stale = await runtime.resolveArtworkFile(for: libraryKey.rawValue, cachedOnly: true)
        XCTAssertNil(stale)
    }

    func testRuntimeResolvesHomePlaylistAndCachedArtworkDomains() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let remote = URL(string: "https://fixture.test/first-cover")!
        HomePaginationProtocol.state.withLock { $0.responses[remote.path] = NeteaseArtworkTestFixture.png }
        let pages = NeteasePageCache(directory: root.appendingPathComponent("home"))
        let playlist = NeteaseMusicPlaylist(id: 12, title: "List", creator: "Other", creatorID: 99,
            artworkURL: nil, trackCount: 1, isFavorites: false)
        let song = NeteaseMusicSong(id: 1, title: "Song", artist: "Artist", album: "Album", artworkURL: remote, duration: 10)
        try await pages.save(NeteasePlaylistDetail(playlist: playlist, songs: [song], addedTimes: [:]), scope: "42", key: "playlist:12")
        let artistDirectory = root.appendingPathComponent("artists")
        let images = NeteaseArtworkCache(directory: artistDirectory.appendingPathComponent("Artwork"), session: network)
        let store = NeteaseHomeStore(directory: root.appendingPathComponent("home"), artworkCache: images)
        let music = NeteaseMusicStore(directory: root.appendingPathComponent("music"), artworkCache: images)
        let artists = NeteaseArtistStore(directory: artistDirectory, artworkSession: network)
        let saved = try savedSession()
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: music, home: store, artists: artists)
        await account.restoreCachedContent()
        await account.restoreHomeCachedContent()
        let runtime = AppRuntime(account: account)
        let resolve = try XCTUnwrap(runtime.artworkLoadAction.resolve)
        let playlistKey = DeferredArtworkKey(domain: .homePlaylist, session: store.sessionRevision, playlistID: 12)
        var publications = 0
        store.onDetailChange = { _ in publications += 1 }
        XCTAssertNil(store.cachedArtworkURL(remote: remote))
        let first = await resolve(playlistKey.rawValue)
        XCTAssertNotNil(first)
        let keys = [
            playlistKey,
            DeferredArtworkKey(domain: .home, session: store.sessionRevision, url: remote),
            DeferredArtworkKey(domain: .music, session: music.sessionRevision, url: remote),
            DeferredArtworkKey(domain: .artists, session: artists.sessionRevision, url: remote)
        ]
        for key in keys {
            let file = await resolve(key.rawValue)
            XCTAssertEqual(file, first, "\(key.domain)")
        }
        let unknown = await resolve("unknown-domain:x:y")
        XCTAssertNil(unknown)
        XCTAssertEqual(HomePaginationProtocol.count(remote.path), 1)
        XCTAssertEqual(publications, 0)
        try await account.logout()
        for key in keys {
            let file = await resolve(key.rawValue)
            XCTAssertNil(file, "Old \(key.domain) keys must stop resolving after logout")
        }
    }

    func testArtworkIndexRestoresOnDemandAndPublishesAnAlreadyCachedCover() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let remote = try XCTUnwrap(URL(string: "https://fixture.test/restored-artwork"))
        HomePaginationProtocol.state.withLock { $0.responses[remote.path] = NeteaseArtworkTestFixture.png }
        let artworkDirectory = root.appendingPathComponent("artwork")
        let writer = NeteaseArtworkCache(directory: artworkDirectory, session: network)
        let saved = try await writer.imageURL(for: remote, scope: "42")
        let images = NeteaseArtworkCache(directory: artworkDirectory, session: network)
        let store = NeteaseHomeStore(directory: root.appendingPathComponent("home"), artworkCache: images)
        await store.activate(try savedSession(), refresh: false)
        XCTAssertNil(store.cachedArtworkURL(remote: remote))
        _ = try await images.imageURL(for: remote, scope: "42")
        var published = Set<URL>()
        store.onArtworkChange = { published.formUnion($0) }
        store.requestArtwork([remote])
        XCTAssertEqual(published, [remote])
        XCTAssertEqual(store.cachedArtworkURL(remote: remote), saved)
        XCTAssertEqual(HomePaginationProtocol.count(remote.path), 1)
        await store.activate(nil, refresh: false)
    }

    func testFirstPageAndCompletePlaybackReuseMetadataAndPreserveOrder() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let first = try await store.detail(id: 12)
        XCTAssertEqual(first.songs.map(\.id), Array(1...100).map(Int64.init))
        XCTAssertEqual(first.orderedTrackIDs.count, 205)
        XCTAssertTrue(first.nextOffset == 100 && !first.isComplete)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 0)
        _ = try await store.detail(id: 12)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        let second = try await store.loadMoreDetail(id: 12)
        XCTAssertEqual(second.nextOffset, 200)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 1)
        let complete = try await store.completeDetail(id: 12)
        XCTAssertEqual(complete.songs.map(\.id), Array(1...205).map(Int64.init))
        XCTAssertTrue(complete.isComplete)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 2)
        _ = try await store.completeDetail(id: 12)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 2)
        await store.flush()
        let restored = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await restored.activate(try savedSession(), refresh: false)
        XCTAssertNil(restored.cachedDetail(id: 12))
        XCTAssertTrue(restored.cachedSongs.isEmpty)
        _ = try await restored.completeDetail(id: 12)
        XCTAssertEqual(restored.cachedDetail(id: 12)?.songs.map(\.id), complete.songs.map(\.id))
        XCTAssertTrue(restored.cachedDetail(id: 12)?.isComplete == true)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 2)
        let pages = NeteasePageCache(directory: root)
        let saved = try await pages.load(NeteasePlaylistDetail.self, scope: "42", key: "playlist:12")
        XCTAssertEqual(saved?.nextOffset, 205)
        await store.activate(nil, refresh: false)
        await restored.activate(nil, refresh: false)
    }

    func testFailedNextPagePreservesVisibleSongsAndCanRetry() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        _ = try await store.detail(id: 12)
        let path = "/eapi/v3/song/detail"
        _ = HomePaginationProtocol.state.withLock { $0.failures.insert(path) }
        do { _ = try await store.loadMoreDetail(id: 12); XCTFail("Expected page failure") }
        catch { XCTAssertEqual(store.cachedDetail(id: 12)?.nextOffset, 100) }
        _ = HomePaginationProtocol.state.withLock { $0.failures.remove(path) }
        let retry = try await store.loadMoreDetail(id: 12)
        XCTAssertEqual(retry.nextOffset, 200)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testNextPageWaitingForRefreshStillAdvancesPastTheVisiblePage() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        _ = try await store.detail(id: 12)
        let started = expectation(description: "Refresh started")
        let path = "/eapi/v6/playlist/detail"
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let refresh = Task { try await store.detail(id: 12, force: true) }
        await fulfillment(of: [started], timeout: 3)
        let next = Task { try await store.loadMoreDetail(id: 12) }
        await Task.yield()
        HomePaginationProtocol.release(path)
        _ = try await refresh.value
        let loaded = try await next.value
        XCTAssertEqual(loaded.nextOffset, 200)
        XCTAssertEqual(HomePaginationProtocol.count(path), 2)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 1)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testCoverLoadingDoesNotPublishPlaylistContent() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        var publications = 0
        store.onDetailChange = { _ in publications += 1 }
        _ = try await store.playlistArtworkFile(id: 12)
        XCTAssertEqual(publications, 0)
        XCTAssertNotNil(store.cachedDetail(id: 12))
        _ = try await store.detail(id: 12)
        XCTAssertGreaterThan(publications, 0)
        XCTAssertEqual(store.cachedDetail(id: 12)?.nextOffset, 100)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testPlaybackJoiningFirstPageCompletesWithoutRepeatingPlaylistRequest() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        let started = expectation(description: "First page started")
        let path = "/eapi/v6/playlist/detail"
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let first = Task { try await store.detail(id: 12) }
        await fulfillment(of: [started], timeout: 3)
        let playback = Task { try await store.completeDetail(id: 12) }
        await Task.yield()
        HomePaginationProtocol.release(path)
        let detail = try await playback.value
        let initial = try await first.value
        XCTAssertEqual(initial.nextOffset, 100)
        XCTAssertEqual(detail.nextOffset, 205)
        XCTAssertTrue(detail.isComplete)
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testCancellingCompletionConsumerKeepsSharedPlaybackRequestAlive() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 101)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        _ = try await store.detail(id: 12)
        let started = expectation(description: "Completion started")
        let path = "/eapi/v3/song/detail"
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let prior = Task { try await store.completeDetail(id: 12) }
        await fulfillment(of: [started], timeout: 3)
        let current = Task { try await store.completeDetail(id: 12) }
        await Task.yield()
        HomePaginationProtocol.state.withLock { $0.blocked.remove(path); $0.started = { _ in } }
        prior.cancel()
        HomePaginationProtocol.release(path)
        _ = await prior.result
        let detail = try await current.value
        XCTAssertEqual(detail.nextOffset, 101)
        XCTAssertTrue(detail.isComplete)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        XCTAssertEqual(HomePaginationProtocol.count(path), 1)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testDailyHistorySurvivesPageCacheEvictionAndRemainsAccountScoped() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = NeteaseMusicSong(id: 9, title: "History", artist: "Artist", album: "Album", artworkURL: nil, duration: 10)
        let snapshot = NeteaseDailySnapshot(date: "2026-10-01", songs: [song])
        let historyDir = root.appendingPathComponent("DailyHistory/42", isDirectory: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: historyDir.appendingPathComponent("\(snapshot.id).json"))
        let store = NeteaseHomeStore(directory: root)
        await store.activate(try savedSession(), refresh: false)
        _ = try await store.loadDailySnapshot(id: snapshot.id)
        let cache = NeteasePageCache(directory: root, capacity: 1)
        try await cache.save("another page", scope: "42", key: "other")
        let restored = NeteaseHomeStore(directory: root)
        await restored.activate(try savedSession(), refresh: false)
        XCTAssertNil(restored.dailySnapshot(id: snapshot.id))
        let archived = try await restored.loadDailySnapshot(id: snapshot.id)
        XCTAssertEqual(archived?.songs.map(\.id), [9])
        await restored.flush()
        await restored.activate(try savedSession(99), refresh: false)
        let otherOwner = try await restored.loadDailySnapshot(id: snapshot.id)
        XCTAssertNil(otherOwner)
        await store.activate(nil, refresh: false)
        await restored.activate(nil, refresh: false)
    }

    func testCompleteCachedPlaylistDoesNotWaitForAnInFlightRefresh() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        _ = try await store.detail(id: 12)
        let started = expectation(description: "Refresh started")
        let ready = expectation(description: "Cached playback ready while refresh waits")
        let path = "/eapi/v6/playlist/detail"
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
        }
        let refresh = Task { try await store.detail(id: 12, force: true) }
        await fulfillment(of: [started], timeout: 3)
        let playback = Task {
            let detail = try await store.completeDetail(id: 12)
            ready.fulfill()
            return detail
        }
        await fulfillment(of: [ready], timeout: 3)
        refresh.cancel()
        HomePaginationProtocol.release(path)
        _ = await refresh.result
        let detail = try await playback.value
        XCTAssertEqual(detail.songs.map(\.id), [1])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 0)
        await store.flush()
        await store.activate(nil, refresh: false)
    }

    func testAccountSwitchCancelsPendingPageAndDoesNotPublishOldSongs() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "Page request started")
        let stopped = expectation(description: "Page request cancelled")
        let path = "/eapi/v6/playlist/detail"
        let network = try paginationNetwork(count: 205)
        defer { network.invalidateAndCancel() }
        HomePaginationProtocol.state.withLock {
            $0.blocked.insert(path)
            $0.started = { if $0 == path { started.fulfill() } }
            $0.stopped = { if $0 == path { stopped.fulfill() } }
        }
        let store = NeteaseHomeStore(client: NeteaseMusicClient(transport: NeteaseAccountClient(session: network)), directory: root)
        await store.activate(try savedSession(), refresh: false)
        let load = Task { try await store.detail(id: 12) }
        await fulfillment(of: [started], timeout: 3)
        await store.activate(try savedSession(99), refresh: false)
        await fulfillment(of: [stopped], timeout: 3)
        do { _ = try await load.value; XCTFail("Old owner request must cancel") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(store.cachedDetail(id: 12))
        XCTAssertTrue(store.cachedSongs.isEmpty)
        XCTAssertEqual(store.userID, 99)
        let pages = NeteasePageCache(directory: root)
        let old = try await pages.load(NeteasePlaylistDetail.self, scope: "42", key: "playlist:12")
        XCTAssertNil(old)
        await store.activate(nil, refresh: false)
    }

    func testDisplayedHomePlaylistStartsPlaybackWithoutRepeatingMetadataRequests() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let priorOwner = LocalLibrary.playbackAccountID
        let priorExternal = LocalLibrary.songLibrary.externalSongs
        defer {
            LocalLibrary.playbackAccountID = priorOwner
            LocalLibrary.songLibrary.replaceExternalSongs(priorExternal)
        }
        let network = try paginationNetwork(count: 1)
        defer { network.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: network))
        let home = NeteaseHomeStore(client: client, directory: root.appendingPathComponent("home"))
        let music = NeteaseMusicStore(client: client, directory: root.appendingPathComponent("music"))
        let saved = try savedSession()
        let account = NeteaseAccount(readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in saved.profile }, cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() },
            clearAvatarCache: {}, music: music, home: home)
        await account.restore()
        let local = LibrarySongItem(id: "local", title: "Local", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        let player = NowPlayingModel(queue: [local], currentIndex: 0, isPlaying: false)
        player.appendLater([local])
        let integration = HomeMusicIntegration(account: account, player: player)
        integration.connect()
        let route = "home:playlist:12"
        _ = integration.destination(for: .playlist(route))
        integration.detailAppeared(route)
        await integration.detailLibrary.loadOnlinePlaylist?(route)
        XCTAssertEqual(integration.detailLibrary.songs(in: route).map(\.id), ["netease:42:1"])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        let rows = integration.detailLibrary.songs(in: route)
        integration.songActions(forPlaylist: route).play(rows, 0, "List")
        for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:1"])
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v6/playlist/detail"), 1)
        XCTAssertEqual(HomePaginationProtocol.count("/eapi/v3/song/detail"), 0)
        integration.cancelPendingPlayback()
        home.onChange = nil; home.onDetailChange = nil; home.onArtworkChange = nil
        player.shutdownPlayback()
        try await account.logout()
    }

    private func songResponse(_ ids: [Int64], key: String) -> Data {
        let songs: [[String: Any]] = ids.map {
            ["id": $0, "name": "Song \($0)", "ar": [["id": 1, "name": "Artist"]], "al": ["id": 1, "name": "Album"], "dt": 1000]
        }
        return try! JSONSerialization.data(withJSONObject: ["code": 200, key: songs])
    }

    private func feedBlock(_ code: String, id: Int64, title: String = "List") -> NeteaseHomeFeed.Block {
        .init(blockCode: code, uiElement: .init(mainTitle: nil, subTitle: .init(title: title), image: nil),
              creatives: [.init(creativeId: code, creativeType: nil, uiElement: nil,
                                resources: [.init(type: "list", id: id, title: title, artist: "Artist", image: nil)])])
    }
    private func feedResponse(_ code: String, id: Int64, cursor: String? = nil) -> Data {
        let value = NeteaseHomeFeed(blocks: [feedBlock(code, id: id)], hasMore: cursor != nil, cursor: cursor)
        struct Response: Encodable { let code = 200; let data: NeteaseHomeFeed }
        return try! JSONEncoder().encode(Response(data: value))
    }

    private func savedSession(_ id: Int64 = 42) throws -> NeteaseSavedSession {
        .init(profile: .init(userID: id, nickname: "Test", avatarURL: nil), credential: try .init(musicU: "test-\(id)"))
    }

    private func paginationNetwork(count: Int) throws -> URLSession {
        let songs: [[String: Any]] = (1...count).map {
            ["id": $0, "name": "Song \($0)", "ar": [["id": 1, "name": "Artist"]], "al": ["id": 1, "name": "Album"], "dt": 1000]
        }
        let playlist: [String: Any] = ["code": 200, "playlist": [
            "id": 12, "name": "List", "creator": ["userId": 42, "nickname": "Test"], "trackCount": count,
            "trackIds": (1...count).map { ["id": $0] }, "tracks": Array(songs.prefix(100))
        ]]
        let responses: [String: Data] = [
            "/eapi/v6/playlist/detail": try JSONSerialization.data(withJSONObject: playlist),
            "/eapi/v3/song/detail": try JSONSerialization.data(withJSONObject: ["code": 200, "songs": songs]),
            "/eapi/user/playlist": Data(#"{"code":200,"playlist":[],"more":false}"#.utf8),
            "/eapi/song/like/get": Data(#"{"code":200,"ids":[]}"#.utf8),
            "/eapi/homepage/block/page": Data(#"{"code":200,"data":{"blocks":[],"hasMore":false}}"#.utf8),
            "/eapi/toplist": Data(#"{"code":200,"list":[]}"#.utf8),
            "/eapi/sub/artist/new/works/song/list": Data(#"{"code":200,"data":{"newWorks":[]}}"#.utf8),
            "/eapi/v1/discovery/new/songs": Data(#"{"code":200,"data":[]}"#.utf8),
            "/eapi/v3/discovery/recommend/songs": Data(#"{"code":200,"data":{"dailySongs":[]}}"#.utf8)
        ]
        HomePaginationProtocol.state.withLock { $0 = .init(responses: responses) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomePaginationProtocol.self]
        return URLSession(configuration: config)
    }

}

private final class HomeFailureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() { }
}

private final class HomePaginationProtocol: URLProtocol, @unchecked Sendable {
    struct State {
        var responses: [String: Data] = [:]
        var sequences: [String: [Data]] = [:]
        var paths: [String] = []
        var failures: Set<String> = []
        var blocked: Set<String> = []
        var pending: [String: [HomePaginationProtocol]] = [:]
        var started: @Sendable (String) -> Void = { _ in }
        var stopped: @Sendable (String) -> Void = { _ in }
    }
    static let state = Mutex(State())
    static func count(_ path: String) -> Int { state.withLock { $0.paths.filter { $0 == path }.count } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let (data, fails, blocks, started) = Self.state.withLock { value in
            value.paths.append(path)
            if value.blocked.contains(path) { value.pending[path, default: []].append(self) }
            let next = value.sequences[path]?.isEmpty == false ? value.sequences[path]!.removeFirst() : value.responses[path]
            return (next ?? Data(#"{"code":200,"recommend":[],"result":[]}"#.utf8),
                    value.failures.contains(path), value.blocked.contains(path), value.started)
        }
        started(path)
        if blocks { return }
        if fails { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        respond(data)
    }
    private func respond(_ data: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        let path = request.url!.path
        let stopped = Self.state.withLock { value in
            value.pending[path]?.removeAll { $0 === self }
            return value.stopped
        }
        stopped(path)
    }
    static func release(_ path: String) {
        let (pending, data) = state.withLock { value in
            value.blocked.remove(path)
            return (value.pending.removeValue(forKey: path) ?? [], value.responses[path] ?? Data())
        }
        for request in pending { request.respond(data) }
    }
}
