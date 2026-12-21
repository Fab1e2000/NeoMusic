import XCTest
@testable import NeoMusic

@MainActor
final class AuditAppPlayerTests: XCTestCase {
    private func makeSong(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album",
                        albumArtist: "Artist", trackNumber: 0, artwork: .missing, duration: 180)
    }

    func testBridgePublishesBothProvidersTogether() {
        let app = AppContainer()
        let track = makeSong("local")
        var bridge = OnlineBridge()
        bridge.resolveQueueDownload = { _ in nil }
        bridge.prepareSongForLibraryAction = { _ in nil }
        bridge.favoriteForAccountSong = { _ in nil }
        XCTAssertEqual(app.resolveQueueDownload(track)?.id, track.id)
        XCTAssertNil(app.favoriteForAccountSong)
        app.installOnlineBridge(bridge)
        XCTAssertNil(app.resolveQueueDownload(track))
        XCTAssertNotNil(app.prepareSongForLibraryAction)
        XCTAssertNotNil(app.favoriteForAccountSong)
    }

    func testDisablingShufflePreservesPlayNextAfterCurrentOccurrence() {
        let model = NowPlayingModel(queue: ["a", "b", "c", "d"].map(makeSong), currentIndex: 0, isPlaying: false)
        let original = model.occurrences
        model.isShuffled = true
        model.occurrences = [original[0], original[2], original[1], original[3]]
        model.currentIndex = 1
        model.insertNext([makeSong("x")])
        let insertedID = model.occurrences[2].id
        model.isShuffled = false
        XCTAssertEqual(model.originalOrder, [original[0].id, original[1].id, original[2].id,
                                             insertedID, original[3].id])
    }

    func testSeekDoesNotCountAsListeningTime() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: false, elapsed: 0)
        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.recordReportingSeek(to: 120, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 121, isActivelyPlaying: true, uptime: 11)
        XCTAssertEqual(model.activeReportingSession?.accumulatedSeconds, 1)
    }

    func testReportingDistinguishesEndReasonsAndEnforcesSkipThreshold() throws {
        let model = NowPlayingModel(queue: [makeSong("a"), makeSong("b")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var events: [NowPlayingModel.PlaybackReportingEvent] = []
        model.onPlaybackFinished = { events.append($0) }

        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 2, isActivelyPlaying: true, uptime: 12)
        model.finishReportingSession(reason: .ui, uptime: 12)
        XCTAssertTrue(events.isEmpty)

        model.noteReportingTrackLoad(position: 0, uptime: 20)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 20)
        model.sampleActiveReportingSession(currentElapsed: 15, isActivelyPlaying: true, uptime: 35)
        model.finishReportingSession(reason: .ui, uptime: 35)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.last?.endReason, .ui)
        XCTAssertEqual(events.last?.playedSeconds, 15)

        model.noteReportingTrackLoad(position: 0, uptime: 40)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 40)
        model.sampleActiveReportingSession(currentElapsed: 180, isActivelyPlaying: true, uptime: 220)
        model.finishReportingSession(reason: .playend, uptime: 220)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last?.endReason, .playend)
        XCTAssertEqual(events.last?.playedSeconds, 180)
    }

    func testBackgroundDraftSnapshotsOnlyWhenPausedAndMergesOnResume() throws {
        let model = NowPlayingModel(queue: [makeSong("a")], currentIndex: 0, isPlaying: true, elapsed: 0)
        var drafts: [NowPlayingModel.PlaybackReportingEvent?] = []
        var finished: [NowPlayingModel.PlaybackReportingEvent] = []
        model.onReportingDraftChanged = { drafts.append($0) }
        model.onPlaybackFinished = { finished.append($0) }

        model.noteReportingTrackLoad(position: 0, uptime: 10)
        model.beginOrUpdateReportingSession(entry: try XCTUnwrap(model.currentEntryID), currentElapsed: 0, uptime: 10)
        model.sampleActiveReportingSession(currentElapsed: 40, isActivelyPlaying: true, uptime: 50)

        // Actively playing in background should not snapshot a draft.
        model.snapshotReportingDraftForBackground(uptime: 50)
        XCTAssertTrue(drafts.isEmpty)

        // Pausing and backgrounding snapshots a draft without finishing the session.
        model.isPlaying = false
        model.pauseReportingSegment(uptime: 50)
        model.snapshotReportingDraftForBackground(uptime: 50)
        XCTAssertEqual(drafts.count, 1)
        XCTAssertEqual(drafts.last??.endReason, .interrupt)
        XCTAssertEqual(drafts.last??.playedSeconds, 40)
        XCTAssertTrue(finished.isEmpty)

        // Resuming clears the draft and merges into one single completion event.
        model.isPlaying = true
        model.sampleActiveReportingSession(currentElapsed: 40, isActivelyPlaying: true, uptime: 100)
        XCTAssertEqual(drafts.count, 2)
        XCTAssertNil(drafts.last ?? nil)
        model.sampleActiveReportingSession(currentElapsed: 180, isActivelyPlaying: true, uptime: 240)
        model.finishReportingSession(reason: .playend, uptime: 240)
        XCTAssertEqual(finished.count, 1)
        XCTAssertEqual(finished.first?.endReason, .playend)
        XCTAssertEqual(finished.first?.playedSeconds, 180)
    }
}
