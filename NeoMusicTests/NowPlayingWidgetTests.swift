import XCTest
@testable import NeoMusic

@MainActor
final class NowPlayingWidgetTests: XCTestCase {
    func testSnapshotStoreRoundTripAndArtworkPruning() throws {
        let tempBase = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        XCTAssertEqual(NowPlayingWidgetStore.readSnapshot(baseURL: tempBase), .empty)

        let artworkDir = try XCTUnwrap(NowPlayingWidgetStore.artworkDirectoryURL(baseURL: tempBase))
        try FileManager.default.createDirectory(at: artworkDir, withIntermediateDirectories: true)
        let keptFile = artworkDir.appending(path: "keep.jpg")
        let staleFile = artworkDir.appending(path: "stale.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: keptFile)
        try Data([0x00, 0x01]).write(to: staleFile)

        let track = NowPlayingWidgetTrack(
            id: "song-1",
            title: "星夜巡航",
            artist: "陈粒",
            artworkFileName: "keep.jpg",
            backdrop: NowPlayingWidgetBackdrop(red: 0.2, green: 0.3, blue: 0.7)
        )
        let snapshot = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000),
            sourceKind: .queue,
            current: track
        )

        XCTAssertTrue(NowPlayingWidgetStore.writeSnapshot(snapshot, baseURL: tempBase))
        let loaded = NowPlayingWidgetStore.readSnapshot(baseURL: tempBase)
        XCTAssertEqual(loaded.current, track)
        XCTAssertEqual(loaded.sourceKind, .queue)

        XCTAssertEqual(
            NowPlayingWidgetStore.artworkFileURL(named: "keep.jpg", baseURL: tempBase)?.standardizedFileURL,
            keptFile.standardizedFileURL
        )
        XCTAssertNil(NowPlayingWidgetStore.artworkFileURL(named: "../keep.jpg", baseURL: tempBase))
        XCTAssertNil(NowPlayingWidgetStore.artworkFileURL(named: "missing.jpg", baseURL: tempBase))

        NowPlayingWidgetStore.pruneArtwork(keeping: ["keep.jpg"], baseURL: tempBase)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile.path))
    }

    func testSnapshotStoreRejectsIncompatibleVersion() throws {
        let tempBase = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let invalid = NowPlayingWidgetSnapshot(
            version: NowPlayingWidgetSnapshot.currentVersion + 99,
            updatedAt: Date(),
            sourceKind: .queue,
            current: nil
        )
        XCTAssertTrue(NowPlayingWidgetStore.writeSnapshot(invalid, baseURL: tempBase))
        XCTAssertEqual(NowPlayingWidgetStore.readSnapshot(baseURL: tempBase), .empty)
    }

    func testNowPlayingModelWidgetStateCallback() {
        let songA = LibrarySongItem(id: "a", title: "Track A", artist: "Artist A", album: "Album", albumArtist: "Artist A", trackNumber: 1, artwork: .missing)
        let songB = LibrarySongItem(id: "b", title: "Track B", artist: "Artist B", album: "Album", albumArtist: "Artist B", trackNumber: 2, artwork: .missing)
        let model = NowPlayingModel(queue: [songA, songB], currentIndex: 0, isPlaying: false, elapsed: 0)
        defer { model.shutdownPlayback() }

        var changeCount = 0
        model.onWidgetStateChange = { changeCount += 1 }

        model.currentIndex = 1
        XCTAssertGreaterThan(changeCount, 0)

        let before = changeCount
        model.isPlaying = true
        XCTAssertGreaterThan(changeCount, before)
    }
}
