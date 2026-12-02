import Synchronization
import Observation
import XCTest
@testable import NeoMusic

@MainActor final class HomeLoginPlaybackTests: XCTestCase {
    private func makeIntegration() -> HomeMusicIntegration {
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {})
        return HomeMusicIntegration(account: account)
    }
    func testHomePublishesOnlyTheThreeFeaturedCardsInDisplayOrder() async throws {
        try await withQuickActionIntegration { account, _, integration, _ in
            let expected: [HomeQuickAction] = [.dailySongs, .privateRadar, .hotSongs]
            XCTAssertEqual(integration.model.quickActions.map(\.action), expected)
            try await account.completeLogin(credential: .init(musicU: "test"))
            XCTAssertEqual(integration.model.quickActions.map(\.action), expected)
        }
    }

    func testSuccessfulLoginDismissalPreservesPlaybackRequest() async throws {
        try await exerciseLogin(cancel: false)
    }
    func testCancelledLoginRequestDoesNotPlayAfterLoginSucceeds() async throws {
        try await exerciseLogin(cancel: true)
    }
    func testQuickActionLoginResumesBatchWithManualQueueConfirmation() async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            integration.requestQuickAction(.privateRoaming)
            XCTAssertTrue(integration.showsLogin)
            XCTAssertEqual(integration.pendingQuickAction, .privateRoaming)
            try await account.completeLogin(credential: .init(musicU: "test"))
            XCTAssertTrue(integration.showsLogin)
            XCTAssertNil(player.pendingPlay)
            integration.loginSucceeded()
            for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(integration.showsLogin)
            XCTAssertNil(integration.pendingQuickAction)
            XCTAssertEqual(player.current.id, "local")
            XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:7", "netease:42:9"])
            XCTAssertEqual(player.pendingPlay?.source, "私人漫游")
            XCTAssertEqual(player.pendingPlay?.continuation?.ownerID, "42")
            XCTAssertNil(player.continuation)
            XCTAssertNil(integration.model.quickActionRoute)
        }
    }
    func testCancelledQuickActionLoginDoesNotResumePlayback() async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            integration.requestQuickAction(.privateRoaming)
            integration.showsLogin = false
            integration.loginDismissed()
            XCTAssertNil(integration.pendingQuickAction)
            try await account.completeLogin(credential: .init(musicU: "test"))
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(player.pendingPlay)
            XCTAssertEqual(player.current.id, "local")
        }
    }
    func testRoamingKeepsPlayingPastTheFirstBatch() async throws {
        let later = #"{"code":200,"data":[{"id":11,"name":"Third","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":10000}]}"#
        defer { HomeLoginProtocol.radioScript.withLock { $0 = [] } }
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            await home.refresh(force: false)
            HomeLoginProtocol.radioScript.withLock { $0 = [later, later, later] }
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<80 where player.pendingPlay == nil && player.sourceTitle != "私人漫游" {
                try await Task.sleep(for: .milliseconds(25))
            }
            if player.pendingPlay != nil { player.confirmPendingPlay() }
            let started = player.queue.map(\.id)
            XCTAssertEqual(player.sourceTitle, "私人漫游")
            XCTAssertFalse(started.isEmpty)
            while player.next != nil {
                player.skipForward()
            }
            player.skipForward()
            for _ in 0..<160 where !player.queue.contains(where: { $0.id == "netease:42:11" }) {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(player.queue.contains(where: { $0.id == "netease:42:11" }))
            XCTAssertFalse(player.hasUserQueuedUpcoming)
            for _ in 0..<160 where player.current.id != "netease:42:11" {
                player.skipForward()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(player.current.id, "netease:42:11")
        }
    }

    func testLocalPlaylistNamedRoamingKeepsFiniteQueueForGuestAndSignedIn() async throws {
        for signedIn in [false, true] {
            try await withQuickActionIntegration { account, _, _, player in
                if signedIn { try await account.completeLogin(credential: .init(musicU: "test")) }
                let first = player.current
                let second = LibrarySongItem(id: "second-local", title: "Second", artist: "", album: "",
                                            albumArtist: "", trackNumber: 0, artwork: .missing)
                player.play([first, second], startingAt: 1, from: "私人漫游")
                XCTAssertFalse(player.queueContinues)
                player.skipForward()
                XCTAssertEqual(player.currentIndex, 0)
                XCTAssertEqual(player.queue.map(\.id), [first.id, second.id])
                XCTAssertNil(player.continuation)
            }
        }
    }

    func testLateRoamingBatchDoesNotAppendToSameNamedLocalPlaylist() async throws {
        let later = #"{"code":200,"data":[{"id":71,"name":"Late song","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":10000}]}"#
        defer { HomeLoginProtocol.radioScript.withLock { $0 = [] } }
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            _ = try await home.performQuickAction(.privateRoaming)
            HomeLoginProtocol.radioScript.withLock { $0 = [later] }
            let requests = HomeLoginProtocol.radioRequestCount.withLock { $0 }
            let responses = HomeLoginProtocol.radioResponseCount.withLock { $0 }
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(10)) }
            player.confirmPendingPlay()
            XCTAssertNotNil(player.continuation)
            for _ in 0..<60 where HomeLoginProtocol.radioRequestCount.withLock({ $0 }) == requests {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThan(HomeLoginProtocol.radioRequestCount.withLock { $0 }, requests)
            let local = LibrarySongItem(id: "replacement-local", title: "Local", artist: "", album: "",
                                       albumArtist: "", trackNumber: 0, artwork: .missing)
            player.play([local], from: "私人漫游", shuffled: false)
            let appended = expectation(description: "A late radio batch changes the replacement queue")
            appended.isInverted = true
            withObservationTracking { _ = player.queue } onChange: { appended.fulfill() }
            for _ in 0..<120 where HomeLoginProtocol.radioResponseCount.withLock({ $0 }) == responses {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertGreaterThan(HomeLoginProtocol.radioResponseCount.withLock { $0 }, responses)
            await fulfillment(of: [appended], timeout: 0.3)
            XCTAssertEqual(player.queue.map(\.id), [local.id])
            XCTAssertNil(player.continuation)
            XCTAssertFalse(player.queueContinues)
        }
    }

    func testRoamingBatchSurvivesCancelledConfirmationAndIsConsumedOnAcceptance() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            guard case .roaming(let preparedID, _) = try await home.performQuickAction(.privateRoaming) else {
                return XCTFail("Home did not prepare a roaming batch")
            }
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertNotNil(player.pendingPlay)
            player.pendingPlay = nil
            guard case .roaming(let retainedID, _) = try await home.performQuickAction(.privateRoaming) else {
                return XCTFail("Cancelled confirmation discarded the batch")
            }
            XCTAssertEqual(retainedID, preparedID)
            XCTAssertEqual(player.current.id, "local")
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(25)) }
            player.confirmPendingPlay()
            XCTAssertEqual(player.queue.map(\.id), ["netease:42:7", "netease:42:9"])
            guard case .roaming(let nextID, _) = try await home.performQuickAction(.privateRoaming) else {
                return XCTFail("The next tap did not prepare another batch")
            }
            XCTAssertNotEqual(nextID, preparedID)
        }
    }
    func testNavigationQuickActionsStaySilentAndPlaybackActionsGiveOneImpact() async throws {
        try await withQuickActionIntegration { account, _, integration, _ in
            try await account.completeLogin(credential: .init(musicU: "test"))
            var pulses: [LibraryHaptics.Feedback] = []
            LibraryHaptics.$output.withValue(.init { pulses.append($0) }) {
                for action in [HomeQuickAction.dailySongs, .hotSongs, .privateRadar] {
                    integration.requestQuickAction(action)
                    XCTAssertTrue(pulses.isEmpty)
                }
                for action in [HomeQuickAction.privateRoaming, .heartMode, .similarSongs] {
                    pulses.removeAll()
                    integration.requestQuickAction(action)
                    XCTAssertEqual(pulses, [.impact])
                }
                integration.cancelPendingPlayback()
            }
        }
    }

    func testOfflineCollectionActionsUseKnownTracksOrFailBeforeLoading() async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            let id = "home:playlist:91"
            let item = LibraryPlaylistItem(id: id, title: "List", artwork: .playlist, sourceOwnerID: "42")
            let songs = [1, 2].map { number in
                LibrarySongItem(id: "netease:42:\(number)", title: "Track", artist: "", album: "",
                                albumArtist: "", trackNumber: number, artwork: .missing)
            }
            let detail = integration.detailLibrary
            detail.setExternalCollection(item: item, songs: songs)
            detail.setPlaylistDetailReceived(true, for: id)
            var denials = 0
            var accepted: [[String]] = []
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denials += 1 })) {
                let accept: @MainActor ([LibrarySongItem]) -> Void = { accepted.append($0.map(\.id)) }
                integration.withCollectionSongs(id, action: accept)
                XCTAssertEqual(accepted, [songs.map(\.id)])
                detail.setOnlineHasMore(id, true)
                integration.withCollectionSongs(id, action: accept)
                XCTAssertEqual(denials, 1)
                XCTAssertEqual(accepted.count, 1)
                player.configureOfflineSongs { $0 == songs[1].id ? songs[1] : nil }
                integration.withCollectionSongs(id, action: accept)
                XCTAssertEqual(accepted, [songs.map(\.id), [songs[1].id]])
                XCTAssertEqual(denials, 1)
            }
        }
    }

    func testOfflineQuickActionDoesNotStartOrRequestLogin() async throws {
        try await withQuickActionIntegration { _, home, integration, player in
            var denied = 0
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denied += 1 })) {
                LibraryHaptics.$output.withValue(.init { _ in XCTFail("Unexpected positive feedback") }) {
                    integration.requestQuickAction(.privateRoaming)
                    XCTAssertEqual(denied, 1)
                    XCTAssertFalse(integration.showsLogin)
                    XCTAssertNil(home.quickActionStates[.privateRoaming])
                    XCTAssertNil(player.pendingPlay)
                }
            }
        }
    }

    func testQuickActionFailuresKeepQueueAndPublishLocalRetryState() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            integration.requestQuickAction(.similarSongs)
            for _ in 0..<60 where home.quickActionStates[.similarSongs] == nil || home.quickActionStates[.similarSongs] == .loading {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(home.quickActionStates[.similarSongs], .failed(NeteaseHomeActionError.noCurrentOnlineSong.localizedDescription))
            XCTAssertEqual(integration.model.quickActionStates[.similarSongs], .failed(NeteaseHomeActionError.noCurrentOnlineSong.localizedDescription))
            XCTAssertEqual(player.current.id, "local")
            XCTAssertNil(player.pendingPlay)
        }
    }
    func testEmptyPlaybackResponseKeepsCurrentSongAndManualQueue() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            let current = LibrarySongItem(id: "netease:42:10", title: "Current", artist: "Artist", album: "Album",
                                          albumArtist: "Artist", trackNumber: 0, artwork: .missing)
            player.play([current], startingAt: 0, from: "Existing")
            player.appendLater([current])
            let queue = player.queue
            integration.requestQuickAction(.similarSongs)
            for _ in 0..<60 where home.quickActionStates[.similarSongs] == nil || home.quickActionStates[.similarSongs] == .loading {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(home.quickActionStates[.similarSongs], .failed(NeteaseHomeActionError.emptySongs.localizedDescription))
            XCTAssertEqual(player.queue, queue)
            XCTAssertTrue(player.hasUserQueuedUpcoming)
            XCTAssertNil(player.pendingPlay)
        }
    }
    func testQuickActionNavigationResumesAfterLoginAndHotChartWorksForGuest() async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            integration.requestQuickAction(.hotSongs)
            for _ in 0..<60 where integration.model.quickActionRoute == nil { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertFalse(integration.showsLogin)
            XCTAssertEqual(integration.model.quickActionRoute, .playlist("home:playlist:12"))
            integration.requestQuickAction(.dailySongs)
            XCTAssertTrue(integration.showsLogin)
            try await account.completeLogin(credential: .init(musicU: "test"))
            integration.loginSucceeded()
            for _ in 0..<60 where integration.model.quickActionRoute == nil { try await Task.sleep(for: .milliseconds(25)) }
            guard let destination = integration.model.quickActionRoute, case .playlist(let route) = destination else {
                return XCTFail("Daily route was not published")
            }
            XCTAssertTrue(route.hasPrefix("home:daily:42:"))
            XCTAssertNil(integration.pendingQuickAction)
            XCTAssertNil(player.pendingPlay)
        }
    }
    func testAccountSwitchDiscardsPendingQuickActionResultAndNavigation() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            try await consumePreparedRoamingBatch(home)
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where home.quickActionStates[.privateRoaming] != .loading { try await Task.sleep(for: .milliseconds(5)) }
            try await account.completeLogin(credential: .init(musicU: "other"))
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertEqual(account.profile?.userID, 43)
            XCTAssertNil(integration.pendingQuickAction)
            XCTAssertNil(integration.model.quickActionRoute)
            XCTAssertNil(player.pendingPlay)
            XCTAssertEqual(player.current.id, "local")
        }
    }
    func testChoosingFeedSongCancelsDelayedQuickActionAndPreservesNewSelection() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            await home.refresh(force: false)
            try await consumePreparedRoamingBatch(home)
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where home.quickActionStates[.privateRoaming] != .loading { try await Task.sleep(for: .milliseconds(5)) }
            integration.model.play(NeteaseHomeCategory.songRecommendations.rawValue, "song/15")
            XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:15"])
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(home.quickActionStates[.privateRoaming])
            XCTAssertNil(integration.model.quickActionStates[.privateRoaming])
            XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:15"])
            XCTAssertEqual(player.current.id, "local")
        }
    }
    func testChoosingAnotherQuickActionCancelsDelayedPlayback() async throws {
        try await withQuickActionIntegration { account, home, integration, player in
            try await account.completeLogin(credential: .init(musicU: "test"))
            try await consumePreparedRoamingBatch(home)
            integration.requestQuickAction(.privateRoaming)
            for _ in 0..<60 where home.quickActionStates[.privateRoaming] != .loading { try await Task.sleep(for: .milliseconds(5)) }
            integration.requestQuickAction(.hotSongs)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while ContinuousClock.now < deadline,
                  integration.model.quickActionRoute == nil || home.quickActionStates[.privateRoaming] != nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(integration.model.quickActionRoute, .playlist("home:playlist:12"))
            XCTAssertNil(home.quickActionStates[.privateRoaming])
            XCTAssertNil(player.pendingPlay)
            XCTAssertEqual(player.current.id, "local")
        }
    }
    private func consumePreparedRoamingBatch(_ home: NeteaseHomeStore) async throws {
        guard case .roaming(let id, _) = try await home.performQuickAction(.privateRoaming) else {
            return XCTFail("Expected prepared roaming batch")
        }
        home.consumeRoamingBatch(id: id)
    }
    func testHomeNavigationSeedsVisibleArtworkBeforeResolvingFirstSongCover() async throws {
        try await withQuickActionIntegration { account, home, integration, _ in
            try await account.completeLogin(credential: .init(musicU: "test"))
            await home.refresh(force: false)
            let route = LibraryRoute.playlist("home:playlist:12")
            let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
            try Data([1]).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let cover = Artwork.file(file)
            let preview = LibraryNavigationPreview(route: route, ownerID: "42", title: "Visible title", subtitle: "Creator", artwork: cover)
            integration.model.prepareNavigation(preview)
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.title, preview.title)
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.artwork, cover)
            let pendingCover = Artwork.deferred(id: "home-playlist:\(account.home!.sessionRevision.uuidString):12", placeholder: .playlist)
            XCTAssertNotNil(integration.destination(for: route))
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.title, "List")
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.artwork, pendingCover)
            await integration.detailLibrary.loadOnlinePlaylist?("home:playlist:12")
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.title, "List")
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:12")?.artwork, pendingCover)
            XCTAssertEqual(integration.detailLibrary.songs(in: "home:playlist:12").map(\.id), ["netease:42:9"])
        }
    }
    func testDailyNavigationSeedsDisplayedCoverAndLoadsRealSnapshotArtwork() async throws {
        try await withQuickActionIntegration { account, home, integration, _ in
            try await account.completeLogin(credential: .init(musicU: "test"))
            await home.refresh(force: false)
            let dailyIndex = try XCTUnwrap(integration.model.quickActions.firstIndex { $0.action == .dailySongs })
            XCTAssertNotNil(integration.model.quickActions[dailyIndex].artwork)
            let visible = Artwork.file(URL(fileURLWithPath: "/tmp/visible-daily-cover.jpg"))
            integration.model.quickActions[dailyIndex].artwork = visible
            integration.requestQuickAction(.dailySongs)
            for _ in 0..<60 where integration.model.quickActionPreview == nil { try await Task.sleep(for: .milliseconds(25)) }
            let preview = try XCTUnwrap(integration.model.quickActionPreview)
            XCTAssertEqual(preview.artwork, visible)
            guard case .playlist(let route) = preview.route else { return XCTFail("Missing daily detail route") }
            XCTAssertEqual(integration.detailLibrary.playlist(route)?.artwork, visible)
            await integration.detailLibrary.loadOnlinePlaylist?(route)
            let loaded = try XCTUnwrap(integration.detailLibrary.playlist(route))
            XCTAssertNotEqual(loaded.artwork, .playlist)
            XCTAssertNotEqual(loaded.artwork, visible)
            XCTAssertEqual(integration.detailLibrary.songs(in: route).map(\.id), ["netease:42:9"])
        }
    }
    func testAccountSwitchClearsNavigationPreviewBeforeAnyDetailWasLoaded() async throws {
        try await withQuickActionIntegration { account, _, integration, _ in
            try await account.completeLogin(credential: .init(musicU: "test"))
            let route = LibraryRoute.playlist("home:playlist:13")
            let preview = LibraryNavigationPreview(route: route, ownerID: "42", title: "Old account", artwork: .favorites)
            integration.model.prepareNavigation(preview)
            try await account.completeLogin(credential: .init(musicU: "other"))
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:13")?.artwork, .playlist)
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:13")?.sourceOwnerID, "43")
            integration.model.prepareNavigation(preview)
            XCTAssertEqual(integration.detailLibrary.playlist("home:playlist:13")?.artwork, .playlist)
        }
    }
    private func withQuickActionIntegration(_ body: (NeteaseAccount, NeteaseHomeStore, HomeMusicIntegration, NowPlayingModel) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HomeLoginProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock {
            session.invalidateAndCancel()
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let home = NeteaseHomeStore(client: client, directory: root.appendingPathComponent("home"))
        let music = NeteaseMusicStore(client: client, directory: root.appendingPathComponent("music"))
        await home.activate(nil, refresh: false)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { .init(userID: $0.musicU == "other" ? 43 : 42, nickname: "Test", avatarURL: nil) },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, music: music, home: home)
        let local = LibrarySongItem(id: "local", title: "Local", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        let player = NowPlayingModel(queue: [local], currentIndex: 0, isPlaying: false)
        player.appendLater([local])
        let priorOwner = LocalLibrary.playbackAccountID
        let priorExternal = LocalLibrary.songLibrary.externalSongs
        let integration = HomeMusicIntegration(account: account, player: player)
        integration.connect()
        defer {
            integration.cancelPendingPlayback(); player.shutdownPlayback(); home.onChange = nil
            LocalLibrary.playbackAccountID = priorOwner
            LocalLibrary.songLibrary.replaceExternalSongs(priorExternal)
        }
        do {
            try await body(account, home, integration, player)
        } catch {
            integration.cancelPendingPlayback()
            do { try await account.logout() }
            catch { XCTFail("Fixture account cleanup failed: \(error)") }
            throw error
        }
        integration.cancelPendingPlayback()
        try await account.logout()
    }
    private func exerciseLogin(cancel: Bool) async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            let route = "home:playlist:12"
            integration.detailAppeared(route)
            let song = LibrarySongItem(id: "home-guest:9", title: "Song", artist: "", album: "", albumArtist: "",
                                       trackNumber: 0, artwork: .missing)
            integration.songActions(forPlaylist: route).play([song], 0, "List")
            XCTAssertTrue(integration.showsLogin)
            integration.detailDisappeared(route)
            if cancel { integration.loginDismissed() }
            try await account.completeLogin(credential: .init(musicU: "test"))
            if !cancel {
                XCTAssertTrue(integration.showsLogin)
                XCTAssertNil(player.pendingPlay)
                integration.loginSucceeded()
                XCTAssertFalse(integration.showsLogin)
                for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(25)) }
                XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:9"])
                XCTAssertEqual(player.pendingPlay?.startingIndex, 0)
                XCTAssertEqual(player.pendingPlay?.collection?.ownerID, "42")
            } else {
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertNil(player.pendingPlay)
                XCTAssertEqual(player.current.id, "local")
            }
        }
    }

    func testLoginPresentationPreservesRequestAndCancellationDiscardsIt() {
        let integration = makeIntegration()
        let route = "home:playlist:42"
        integration.detailAppeared(route)
        selectGuestSong(7, route: route, integration: integration)
        XCTAssertTrue(integration.showsLogin)
        integration.detailDisappeared(route)
        XCTAssertEqual(integration.pending?.route, route)
        integration.showsLogin = false
        integration.loginDismissed()
        XCTAssertNil(integration.pending)
    }
    func testStoreActivationDoesNotConsumePendingPlaybackBeforeSheetSuccess() async throws {
        try await withQuickActionIntegration { account, _, integration, player in
            let route = "home:playlist:12"
            integration.detailAppeared(route)
            selectGuestSong(9, route: route, integration: integration)
            try await account.completeLogin(credential: .init(musicU: "test"))
            XCTAssertNotNil(integration.pending)
            XCTAssertTrue(integration.showsLogin)
            XCTAssertNil(player.pendingPlay)
            integration.loginDismissed()
        }
    }
    func testFilteredAndReorderedHomePlaylistRowsDriveQueueAfterLogin() async throws {
        HomeLoginProtocol.multiplePlaylistTracks.withLock { $0 = true }
        defer { HomeLoginProtocol.multiplePlaylistTracks.withLock { $0 = false } }
        try await withQuickActionIntegration { account, _, integration, player in
            let route = "home:playlist:12"
            XCTAssertNotNil(integration.destination(for: .playlist(route)))
            integration.detailAppeared(route)
            await integration.detailLibrary.loadOnlinePlaylist?(route)
            let tracks = integration.detailLibrary.songs(in: route)
            XCTAssertEqual(tracks.map(\.id), ["home-guest:7", "home-guest:8", "home-guest:9"])
            let filtered = [try XCTUnwrap(tracks.last), try XCTUnwrap(tracks.first)]
            integration.songActions(forPlaylist: route).play(filtered, 0, "List")
            XCTAssertTrue(integration.showsLogin)

            try await account.completeLogin(credential: .init(musicU: "test"))
            integration.loginSucceeded()
            for _ in 0..<60 where player.pendingPlay == nil { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertEqual(player.pendingPlay?.startingIndex, 0)
            XCTAssertEqual(player.pendingPlay?.songs.map(\.id), ["netease:42:9", "netease:42:7"])
            XCTAssertEqual(integration.detailLibrary.songs(in: route).map(\.id), ["netease:42:7", "netease:42:8", "netease:42:9"])
        }
    }

    func testSamePlaylistOnAnotherPageCancelsEarlierIntent() {
        let integration = makeIntegration()
        let route = "home:playlist:42"
        let firstPage = UUID()
        integration.detailAppeared(route, pageID: firstPage)
        selectGuestSong(7, route: route, integration: integration)
        let secondPage = UUID()
        integration.detailAppeared(route, pageID: secondPage)
        XCTAssertNil(integration.pending)
        selectGuestSong(8, route: route, integration: integration)
        integration.detailDisappeared(route, pageID: firstPage)
        XCTAssertEqual(integration.pending?.pageID, secondPage)
    }

    func testNewRequestReplacesPriorAndLeavingDetailCancels() {
        let integration = makeIntegration()
        let route = "home:playlist:42"
        integration.detailAppeared(route)
        selectGuestSong(7, route: route, integration: integration)
        selectGuestSong(8, route: route, integration: integration)
        guard case .rows(let songIDs, let index)? = integration.pending?.selection else {
            return XCTFail("Missing row selection")
        }
        XCTAssertEqual(songIDs, [8])
        XCTAssertEqual(index, 0)
        integration.showsLogin = false
        integration.detailDisappeared(route)
        XCTAssertNil(integration.pending)
    }

    private func selectGuestSong(_ id: Int, route: String, integration: HomeMusicIntegration) {
        let song = LibrarySongItem(id: "home-guest:\(id)", title: "Song", artist: "", album: "", albumArtist: "",
                                   trackNumber: 0, artwork: .missing)
        integration.songActions(forPlaylist: route).play([song], 0, "List")
    }
}

private final class HomeLoginProtocol: URLProtocol, @unchecked Sendable {
    static let radioScript = Mutex<[String]>([])
    static let radioRequestCount = Mutex(0)
    static let radioResponseCount = Mutex(0)
    static let multiplePlaylistTracks = Mutex(false)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        let body: String
        switch path {
        case "/eapi/v6/playlist/detail":
            Thread.sleep(forTimeInterval: 0.15)
            body = Self.multiplePlaylistTracks.withLock { $0 }
                ? #"{"code":200,"playlist":{"id":12,"name":"List","creator":{"userId":42,"nickname":"Test"},"trackCount":3,"trackIds":[{"id":7},{"id":8},{"id":9}]}}"#
                : #"{"code":200,"playlist":{"id":12,"name":"List","creator":{"userId":42,"nickname":"Test"},"trackCount":1,"trackIds":[{"id":9}]}}"#
        case "/eapi/v3/song/detail":
            body = Self.multiplePlaylistTracks.withLock { $0 }
                ? #"{"code":200,"songs":[{"id":7,"name":"First","ar":[],"al":{"name":"Album"},"dt":10000},{"id":8,"name":"Middle","ar":[],"al":{"name":"Album"},"dt":10000},{"id":9,"name":"Last","ar":[],"al":{"name":"Album"},"dt":10000}]}"#
                : #"{"code":200,"songs":[{"id":9,"name":"Song","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":10000}]}"#
        case "/eapi/user/playlist": body = #"{"code":200,"playlist":[],"more":false}"#
        case "/eapi/song/like/get": body = #"{"code":200,"ids":[]}"#
        case "/eapi/v3/discovery/recommend/songs": body = #"{"code":200,"data":{"dailySongs":[{"id":9,"name":"Daily song","ar":[{"name":"Artist"}],"al":{"name":"Album","picUrl":"https://fixture.test/daily-cover"},"dt":10000}]}}"#
        case "/eapi/v1/radio/get":
            Self.radioRequestCount.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.15)
            let scripted = Self.radioScript.withLock { bodies -> String? in
                guard !bodies.isEmpty else { return nil }
                return bodies.removeFirst()
            }
            body = scripted ?? #"{"code":200,"data":[{"id":7,"name":"First","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":10000},{"id":9,"name":"Second","ar":[{"name":"Artist"}],"al":{"name":"Album"},"dt":10000}]}"#
        case "/eapi/toplist": body = #"{"code":200,"list":[{"id":12,"name":"热歌榜"}]}"#
        case "/eapi/homepage/block/page": body = #"{"code":200,"data":{"blocks":[{"blockCode":"HOMEPAGE_BLOCK_STYLE_RCMD","uiElement":{"subTitle":{"title":"根据《Seed》推荐"}},"creatives":[{"resources":[{"resourceType":"song","resourceId":"15","song":{"id":15,"title":"Feed song","artist":"Artist","album":"Album","duration":20,"unavailable":false}}]}]}],"hasMore":false}}"#
        case "/eapi/sub/artist/new/works/song/list": body = #"{"code":200,"data":{"newWorks":[]}}"#
        case "/eapi/v1/discovery/new/songs": body = #"{"code":200,"data":[]}"#
        case "/eapi/v1/discovery/simiSong": body = #"{"code":200,"songs":[]}"#
        default: body = #"{"code":200,"result":[],"recommend":[]}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
        if path == "/eapi/v1/radio/get" { Self.radioResponseCount.withLock { $0 += 1 } }
    }
    override func stopLoading() {}
}
