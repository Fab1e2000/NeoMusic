import XCTest
@testable import NeoMusic

@MainActor
final class HomePlaybackTests: XCTestCase {
    private func song(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album", albumArtist: "Artist",
                        trackNumber: 1, artwork: .missing)
    }

    private func makeHome() -> HomeMusicIntegration {
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw CancellationError() }, cachedAvatar: { _ in nil },
            loadAvatar: { _ in throw CancellationError() }, clearAvatarCache: {})
        let player = NowPlayingModel(queue: [song("original")], currentIndex: 0, isPlaying: false,
                                     defaults: autoplayTestDefaults())
        return HomeMusicIntegration(account: account, container: AppContainer(), player: player)
    }

    func testStationRestoresSelectedSongAndReopeningResumesWithoutReplacingQueue() {
        let home = makeHome()
        let player = home.player
        let key = "similarSong:card"
        home.heroStationSessions[key] = .init(key: key, sourceTitle: "Station", continuation: nil,
            songs: [song("first"), song("second")], currentIndex: 1)
        var opened = 0
        home.openNowPlaying = { opened += 1 }
        home.runSimilarSongsPlayback(cardID: "card", songIDs: [1], stationTitle: "Station")
        XCTAssertEqual(player.current.id, "second")
        XCTAssertEqual(player.queue.map(\.id), ["first", "second"])
        let entries = player.entryIDs
        player.select(0)
        player.togglePlayback()
        XCTAssertFalse(player.isPlaying)
        home.runSimilarSongsPlayback(cardID: "card", songIDs: [1], stationTitle: "Station")
        XCTAssertEqual(player.entryIDs, entries)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(home.heroStationSessions[key]?.currentIndex, 0)
        player.play([song("other")], from: "Other", shuffled: false)
        home.syncActiveHeroStationProgress()
        XCTAssertEqual(home.heroStationSessions[key]?.songs.map(\.id), ["first", "second"])
        home.pruneHeroStationSessions(for: [], home: nil)
        XCTAssertNil(home.heroStationSessions[key])
    }

    func testStationSwitchWaitsForConfirmationWhenManualQueueExists() {
        let home = makeHome()
        let player = home.player
        player.appendLater([song("manual")])
        let key = "similarSong:card"
        home.heroStationSessions[key] = .init(key: key, sourceTitle: "Station", continuation: nil,
            songs: [song("target")], currentIndex: 5)
        home.runSimilarSongsPlayback(cardID: "card", songIDs: [1], stationTitle: "Station")
        XCTAssertEqual(player.queue.map(\.id), ["original", "manual"])
        XCTAssertNil(home.activeHeroStation)
        XCTAssertNotNil(player.pendingPlay)
        player.confirmPendingPlay()
        XCTAssertEqual(player.current.id, "target")
        XCTAssertEqual(home.activeHeroStation?.key, key)
        XCTAssertEqual(home.activeHeroStation?.queueGeneration, player.queueGeneration)
    }

    func testDismissingLoginCancelsGuestStationRequest() {
        let home = makeHome()
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: {})) {
            home.requestSimilarSongsPlayback(cardID: "card", songIDs: [1], stationTitle: "Station")
        }
        XCTAssertTrue(home.showsLogin)
        XCTAssertNotNil(home.pendingAction)
        home.loginDismissed()
        XCTAssertNil(home.pendingAction)
        XCTAssertFalse(home.showsLogin)
        XCTAssertEqual(home.player.current.id, "original")
        XCTAssertFalse(home.player.isPlaying)
    }
}
