import XCTest
import FrontAMCore
import FrontAMPages
import FrontAMPlayer
import AVFoundation
import MediaPlayer
import UIKit
@testable import NeoMusic

extension PlaybackTests {
    private func queuePlayerState(in model: NowPlayingModel, prepared: Bool = false) async throws -> PlaybackDeckState {
        let engine = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "_audio" }?.value as? LocalPlaybackEngine)
        return await engine.debugBackendState(prepared: prepared)
    }

    func testClockKeepsUIProgressWithoutRepublishingNowPlayingUntilPlaybackChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        var first = song("first")
        first.duration = 99
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        model.configurePlayback(resolveURL: { $0 == "missing" ? nil : url }, persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }
        model.play([first, song("second"), song("missing")], from: "test", shuffled: false)
        for _ in 0..<100 where model.elapsed < 0.4 || model.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertGreaterThanOrEqual(model.elapsed, 0.4)
        let center = MPNowPlayingInfoCenter.default()
        let initial = try XCTUnwrap(center.nowPlayingInfo)
        XCTAssertEqual(initial[MPMediaItemPropertyPlaybackDuration] as? Double ?? 0, 4, accuracy: 0.1)
        XCTAssertEqual(initial[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        let publishedTime = try XCTUnwrap(initial[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double)
        let progress = model.elapsed
        for _ in 0..<100 where model.elapsed < progress + 0.4 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(model.elapsed, progress + 0.4)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, publishedTime,
                       "The system extrapolates elapsed time between semantic playback changes")

        model.togglePlayback()
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, model.elapsed)
        model.elapsed = 2
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 2)
        model.togglePlayback()
        if let resume = engine.activation {
            await resume.value
        } else {
            for _ in 0..<100 where !engine.isPlaybackConfirmed {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        model.select(1)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "second")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
        model.select(2)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "missing")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        await model.flushQueuePersistence()
    }

    func testManualNextReusesPreparedOccurrencesAndPreservesPauseAndLoop() async throws {
        let suite = "PlaybackTests.ManualNext.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("a")], currentIndex: 0, isPlaying: false, defaults: defaults)
        defer { model.shutdownPlayback() }
        let state = root.appendingPathComponent("queue.json")
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: state)
        model.startCurrent()
        let ids = model.entryIDs
        for index in [1, 2, 0] {
            let prepared = try await queuePlayerState(in: model, prepared: true)
            model.select(index)
            let current = try await queuePlayerState(in: model)
            XCTAssertEqual(current.deckID, prepared.deckID, "Manual next should keep the prepared decoded stream")
            XCTAssertEqual(model.currentIndex, index)
            XCTAssertEqual(model.entryIDs, ids)
            XCTAssertFalse(model.isPlaying)
            XCTAssertEqual(model.elapsed, 0, accuracy: 0.01)
            await model.flushQueuePersistence()
            let saved = try XCTUnwrap(PlaybackQueuePersistence.load(from: state))
            XCTAssertEqual(saved.index, index)
        }
    }

    func testManualNextReusesPreparedItemWhilePlaying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: true)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        let prepared = try await queuePlayerState(in: model, prepared: true)
        model.select(1)
        let current = try await queuePlayerState(in: model)
        XCTAssertEqual(current.deckID, prepared.deckID)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.current.id, "b")
        await model.flushQueuePersistence()
    }

    func testPreparedAdvanceCommitsItsOwnQualityAndClearsUnknownLocalQuality() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let songs = [song("lossless-copy"), song("high-copy"), song("local-file")]
        let qualities: [String?] = ["lossless", "exhigh", nil]
        let model = NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveResource: { id in
            let index = try XCTUnwrap(songs.firstIndex { $0.id == id })
            return PlaybackResource(url: url, quality: qualities[index])
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(model.actualQuality, "lossless")
        for index in 1...2 {
            for _ in 0..<100 where (try await queuePlayerState(in: model, prepared: true)).itemID == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let prepared = try await queuePlayerState(in: model, prepared: true)
            model.select(index)
            let current = try await queuePlayerState(in: model)
            XCTAssertEqual(current.deckID, prepared.deckID)
            XCTAssertEqual(model.currentIndex, index)
            XCTAssertEqual(model.actualQuality, qualities[index])
            XCTAssertFalse(model.isPlaying)
        }
        await model.flushQueuePersistence()
    }

    func testManualSelectionFallsBackForDifferentOrMissingPreparedItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { id in id == "a" ? url : root.appendingPathComponent("missing.wav") },
                                persistenceURL: root.appendingPathComponent("queue.json"))
        model.repeatMode = .one
        model.startCurrent()
        let repeated = try await queuePlayerState(in: model, prepared: true)
        model.select(1)
        let current = try await queuePlayerState(in: model)
        XCTAssertNotEqual(current.deckID, repeated.deckID)
        XCTAssertNil(current.itemID)
        XCTAssertEqual(model.current.id, "b")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testManualPreviousLoadsRequestedItemRatherThanPreparedNext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("c")], currentIndex: 1, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        let preparedNext = try await queuePlayerState(in: model, prepared: true)
        model.select(0)
        let current = try await queuePlayerState(in: model)
        XCTAssertNotNil(current.itemID)
        XCTAssertNotEqual(current.deckID, preparedNext.deckID)
        XCTAssertEqual(model.current.id, "a")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testTransientResourceFailureAutoRetriesAndSucceedsSilently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false,
                                    playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
        model.repeatMode = .off
        defer { model.shutdownPlayback() }
        var attempts = 0
        model.configurePlayback(resolveResource: { _ in
            attempts += 1
            if attempts < 3 { throw URLError(.networkConnectionLost) }
            return PlaybackResource(url: url)
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testRepeatedTransientFailuresShowUnifiedMessageAndManualRetryRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: true,
                                    playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
        model.repeatMode = .off
        defer { model.shutdownPlayback() }
        @MainActor final class FailureState {
            var attempts = 0
            var shouldFail = true
        }
        let state = FailureState()
        model.configurePlayback(resolveResource: { _ in
            state.attempts += 1
            if state.shouldFail { throw URLError(.timedOut) }
            return PlaybackResource(url: url)
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(state.attempts, 3)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.errorMessage, NowPlayingModel.unifiedPlaybackErrorMessage)

        state.shouldFail = false
        model.retryCurrentPlayback()
        await model.waitForResourceResolution()
        XCTAssertEqual(state.attempts, 4)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPlaying)
        await model.flushQueuePersistence()
    }

    func testActionableErrorsSkipAutoRetryAndShowSpecificReason() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(Error, String)] = [
            (NeteaseAccountError.authenticationRequired, "请登录网易云音乐。"),
            (NeteaseMusicError.unavailable, "此歌曲当前没有可用的完整音源。"),
            (CocoaError(.fileReadNoSuchFile), "文件已移除或不可用"),
        ]
        for (error, expected) in cases {
            let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: true,
                                        playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
            defer { model.shutdownPlayback() }
            var attempts = 0
            model.configurePlayback(resolveResource: { _ in
                attempts += 1
                throw error
            }, persistenceURL: root.appendingPathComponent("queue-\(UUID().uuidString).json"))
            model.startCurrent()
            await model.waitForResourceResolution()
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(model.errorMessage, expected)
            XCTAssertFalse(model.isPlaying)
        }
    }
}
