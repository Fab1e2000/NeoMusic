import XCTest
@testable import NeoMusic
@testable import FrontAMPlayer

@MainActor
final class NowPlayingLyricsLoadingTests: XCTestCase {
    func testImportedLyricsForOnlineTrackTakePrecedenceAndUseExactIdentity() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("custom.lrc")
        try Data("[00:02]Imported".utf8).write(to: input)
        let reader = PlayerLyricsStoreAdapter(storageDirectory: root.appendingPathComponent("imports"), root: root,
                                              resolveAudioURL: { _ in nil })
        await reader.configureRemoteLyrics { id in
            LyricsDocument(plainText: "Remote \(id)")
        }
        try await reader.importFile(input, trackID: "netease:12:34")

        let imported = try await reader.load(trackID: "netease:12:34")
        XCTAssertEqual(imported.lines.map(\.text), ["Imported"])
        XCTAssertEqual(imported.source, "已导入歌词")
        let otherOwner = try await reader.load(trackID: "netease:99:34")
        XCTAssertEqual(otherOwner.plainText, "Remote netease:99:34")
    }

    func testUndisplayableTimedImportsPreserveExistingLyricsAndLegacyFallback() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("custom.lrc")
        let storage = root.appendingPathComponent("imports")
        let id = "netease:12:34"
        let reader = PlayerLyricsStoreAdapter(storageDirectory: storage, root: root, resolveAudioURL: { _ in nil })
        await reader.configureRemoteLyrics { _ in LyricsDocument(plainText: "Remote") }

        try Data("[00:02]Existing lyrics".utf8).write(to: input)
        try await reader.importFile(input, trackID: id)
        for unusable in ["[00:01]\n[00:07]", "[00:00]纯音乐，请欣赏"] {
            try Data(unusable.utf8).write(to: input)
            do {
                try await reader.importFile(input, trackID: id)
                XCTFail("Imported lyrics must contain displayable text")
            } catch LyricsReader.Failure.invalidFile {}
            let retained = try await reader.load(trackID: id)
            XCTAssertEqual(retained.lines.first?.text, "Existing lyrics")
        }

        let saved = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil).first)
        let legacyBytes = Data("[00:00]纯音乐，请欣赏".utf8)
        try legacyBytes.write(to: saved)
        let fallback = try await reader.load(trackID: id)
        XCTAssertEqual(fallback.plainText, "Remote")
        XCTAssertEqual(try Data(contentsOf: saved), legacyBytes)
    }

    func testLoadingFeedbackWaitsThreeSeconds() async throws {
        let feedback = NowPlayingLyricsLoadingFeedback()
        let started = ContinuousClock.now
        let task = Task { await feedback.waitToShow(for: "first") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(feedback.visibleTrackID)
        await task.value
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .seconds(3))
        XCTAssertEqual(feedback.visibleTrackID, "first")
    }

    func testCancelledPreviousTrackCannotReplaceCurrentFeedback() async {
        let feedback = NowPlayingLyricsLoadingFeedback()
        let delay = LyricsFeedbackDelay(started: expectation(description: "Old delay started"))
        let oldTask = Task { await feedback.waitToShow(for: "old", wait: delay.wait) }
        await fulfillment(of: [delay.started], timeout: 1)
        oldTask.cancel()

        await feedback.waitToShow(for: "new", wait: {})
        XCTAssertEqual(feedback.visibleTrackID, "new")
        delay.finish()
        await oldTask.value
        XCTAssertEqual(feedback.visibleTrackID, "new")
    }

    func testFinishingOrHidingLoadCancelsDelayedFeedback() async {
        let feedback = NowPlayingLyricsLoadingFeedback()
        let delay = LyricsFeedbackDelay(started: expectation(description: "Visible load started"))
        let task = Task { await feedback.waitToShow(for: "song", wait: delay.wait) }
        await fulfillment(of: [delay.started], timeout: 1)
        task.cancel()
        feedback.reset()
        delay.finish()
        await task.value
        XCTAssertNil(feedback.visibleTrackID)

        await feedback.waitToShow(for: "song", wait: {})
        XCTAssertEqual(feedback.visibleTrackID, "song")
        feedback.reset()
        XCTAssertNil(feedback.visibleTrackID)
    }
}

@MainActor
private final class LyricsFeedbackDelay {
    let started: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?

    init(started: XCTestExpectation) { self.started = started }

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }
}
