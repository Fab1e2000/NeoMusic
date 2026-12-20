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
}
