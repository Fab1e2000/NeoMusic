import AVFoundation
import MediaPlayer
import Network
import Synchronization
import XCTest
@testable import NeoMusic

extension PlayerEngineTests {
    func testInterruptionResumesOnlyPreservedIntent() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        engine.handleInterruption(began: true)
        XCTAssertFalse(engine.isPlaying)
        engine.handleInterruption(began: false, shouldResume: true)
        try await waitUntil({ engine.isPlaying })
        XCTAssertTrue(engine.isPlaying)
        engine.handleInterruption(began: true)
        engine.pause()
        engine.handleInterruption(began: false, shouldResume: true)
        XCTAssertFalse(engine.isPlaying)
        engine.play()
        engine.handleInterruption(began: true)
        engine.handleInterruption(began: false, shouldResume: false)
        XCTAssertFalse(engine.isPlaying)
    }

    func testSessionActivationPublishesPlayingOnlyAfterSuccessAndSharesPendingRequest() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        XCTAssertTrue(engine.isActivating)
        XCTAssertFalse(engine.isPlaying)
        engine.play()
        try await waitUntil({ await activation.count == 1 })
        try await activation.complete()
        try await waitUntil({ engine.isPlaying })
        XCTAssertFalse(engine.isActivating)
        XCTAssertNil(engine.error)
        engine.play()
        let requests = await activation.count
        XCTAssertEqual(requests, 1)
    }

    func testFailedAndDeclinedSessionActivationStayPaused() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let results: [Result<Bool, Error>] = [
            .success(false),
            .failure(URLError(.cannotConnectToHost)),
            .failure(NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue))
        ]
        for result in results {
            let activation = SessionActivation()
            let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
            defer { engine.shutdown() }
            engine.load(url: url, autoplay: true)
            try await waitUntil({ await activation.count == 1 })
            try await activation.complete(with: result)
            try await waitUntil({ !engine.isActivating })
            XCTAssertFalse(engine.isPlaying)
            XCTAssertEqual(engine.error, "暂时无法播放，请稍后再试")
        }
    }

    func testAutomaticResumeFailureStaysPausedWithoutErrorAndAllowsManualRetry() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let results: [Result<Bool, Error>] = [
            .success(false),
            .failure(NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.insufficientPriority.rawValue))
        ]
        for result in results {
            let activation = SessionActivation()
            let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
            defer { engine.shutdown() }
            engine.load(url: url, position: 1.25, autoplay: true)
            try await waitUntil({ await activation.count == 1 })
            try await activation.complete()
            try await waitUntil({ engine.isPlaying && !engine.isLoading })
            engine.handleInterruption(began: true)
            let paused = engine.elapsed
            engine.handleInterruption(began: false, shouldResume: true)
            let automaticResume = engine.activation
            try await waitUntil({ await activation.count == 2 })
            try await activation.complete(1, with: result)
            await automaticResume?.value
            XCTAssertFalse(engine.isPlaying)
            XCTAssertFalse(engine.isActivating)
            XCTAssertNil(engine.error)
            XCTAssertEqual(engine.elapsed, paused, accuracy: 0.05)
            let backendState = await engine.debugBackendState()
            XCTAssertEqual(backendState.rate, 0)

            engine.play()
            try await waitUntil({ await activation.count == 3 })
            try await activation.complete(2)
            try await waitUntil({ engine.isPlaying })
            XCTAssertNil(engine.error)
        }
    }

    func testManualPlayDuringAutomaticResumeReportsActivationFailure() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        try await activation.complete()
        try await waitUntil({ engine.isPlaying && !engine.isLoading })
        engine.handleInterruption(began: true)
        engine.handleInterruption(began: false, shouldResume: true)
        try await waitUntil({ await activation.count == 2 })
        let automaticResume = engine.activation
        engine.play()
        try await activation.complete(1, with: .success(false))
        await automaticResume?.value
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isActivating)
        XCTAssertEqual(engine.error, "暂时无法播放，请稍后再试")
        let requests = await activation.count
        XCTAssertEqual(requests, 2)
    }

    func testUserPauseCancelsAutomaticResumeWithoutPublishingLateFailure() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        try await activation.complete()
        try await waitUntil({ engine.isPlaying && !engine.isLoading })
        engine.handleInterruption(began: true)
        engine.handleInterruption(began: false, shouldResume: true)
        try await waitUntil({ await activation.count == 2 })
        let automaticResume = engine.activation
        engine.pause()
        try await activation.complete(1, with: .failure(URLError(.cancelled)))
        await automaticResume?.value
        engine.handleInterruption(began: false, shouldResume: true)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isActivating)
        XCTAssertNil(engine.error)
        let requests = await activation.count
        XCTAssertEqual(requests, 2)
    }

    func testCancelledSessionActivationCannotResumeAfterUserOrSystemStop() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let stops: [(String, (LocalPlaybackEngine) -> Void)] = [
            ("pause", { $0.pause() }),
            ("stop", { $0.stop() }),
            ("shutdown", { $0.shutdown() }),
            ("replacement", { $0.load(url: url) }),
            ("interruption", { $0.handleInterruption(began: true) }),
            ("route", { _ in
                NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification,
                    object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
            })
        ]
        for (name, stop) in stops {
            let activation = SessionActivation()
            let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
            defer { engine.shutdown() }
            engine.load(url: url, autoplay: true)
            try await waitUntil({ await activation.count == 1 })
            let pending = engine.activation
            stop(engine)
            XCTAssertFalse(engine.isActivating, name)
            try await activation.complete()
            await pending?.value
            XCTAssertFalse(engine.isPlaying, name)
            XCTAssertFalse(engine.isActivating, name)
            XCTAssertNil(engine.error, name)
        }
    }

    func testNewPlayRequestSurvivesLateFailureFromPreviousActivation() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        let previous = engine.activation
        engine.pause()
        engine.play()
        try await waitUntil({ await activation.count == 2 })
        try await activation.complete(1)
        try await waitUntil({ engine.isPlaying })
        try await activation.complete(0, with: .failure(URLError(.cancelled)))
        await previous?.value
        XCTAssertTrue(engine.isPlaying)
        XCTAssertFalse(engine.isActivating)
        XCTAssertNil(engine.error)
    }

    func testSwitchingTracksDuringActivationUsesOnlyTheNewRequest() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: first, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        let previous = engine.activation
        engine.load(url: second, autoplay: true)
        try await waitUntil({ await activation.count == 2 })
        try await activation.complete(0)
        await previous?.value
        XCTAssertTrue(engine.isActivating)
        XCTAssertFalse(engine.isPlaying)
        try await activation.complete(1)
        try await waitUntil({ engine.isPlaying && !engine.isLoading && engine.duration > 0 })
        XCTAssertEqual(engine.duration, 6, accuracy: 0.1)
    }

    func testPreparedAdvancePreservesPendingPlaybackIntent() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        var advances = 0
        engine.onAdvanced = { _ in advances += 1 }
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        XCTAssertTrue(engine.advancePrepared())
        try await waitUntil({ await activation.count == 2 })
        try await activation.complete(0)
        try await activation.complete(1)
        try await waitUntil({ engine.isPlaying && engine.duration > 0 })
        XCTAssertEqual(engine.duration, 6, accuracy: 0.1)
        XCTAssertEqual(advances, 1)
    }

    func testResourceReplacementPreservesPendingPlaybackIntent() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let activation = SessionActivation()
        let engine = LocalPlaybackEngine(activateSession: { try await activation.activate() })
        defer { engine.shutdown() }
        engine.load(url: first, autoplay: true)
        try await waitUntil({ await activation.count == 1 })
        let previous = engine.activation
        var swaps = 0
        try await engine.replaceResource(PlaybackResource(url: second), onSwapped: { swaps += 1 }, shouldResume: { true })
        XCTAssertEqual(swaps, 1)
        try await waitUntil({ await activation.count == 2 })
        try await activation.complete(1)
        try await waitUntil({ engine.isPlaying && engine.duration > 0 })
        try await activation.complete(0, with: .failure(URLError(.cancelled)))
        await previous?.value
        XCTAssertTrue(engine.isPlaying)
        XCTAssertNil(engine.error)
        XCTAssertEqual(engine.duration, 6, accuracy: 0.1)
    }
}
