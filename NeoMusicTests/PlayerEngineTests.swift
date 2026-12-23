import AVFoundation
import MediaPlayer
import Network
import Synchronization
import XCTest
@testable import NeoMusic

@MainActor final class PlayerEngineTests: XCTestCase {
    func testMissingFileDoesNotPretendToPlay() {
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: URL(fileURLWithPath: "/nonexistent/track.wav"), autoplay: true)
        XCTAssertNotNil(engine.error)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isLoading)
    }
    func testSuccessfulLoadSeekPauseAndCancellation() async throws {
        let url = try PlayerTestFixtures.silentAudio()
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: url)
        for _ in 0..<50 where engine.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(engine.error)
        XCTAssertFalse(engine.isLoading)
        engine.seek(to: 0.5)
        XCTAssertEqual(engine.elapsed, 0.5)
        engine.pause()
        XCTAssertFalse(engine.isPlaying)
        engine.load(url: url)
        engine.load(url: URL(fileURLWithPath: "/nonexistent/track.wav"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(engine.error)
        XCTAssertFalse(engine.isLoading)
        engine.stop()
        XCTAssertNil(engine.error)
        XCTAssertEqual(engine.elapsed, 0)
    }
    func testCrossfadeDefaultsOffAndCancelsWhenStopped() throws {
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        XCTAssertFalse(engine.crossfadeEnabled)
        engine.crossfadeEnabled = true
        engine.stop()
        XCTAssertFalse(engine.isCrossfading)
        XCTAssertFalse(engine.isPlaying)
    }
    private func waitUntil(_ predicate: @MainActor () async -> Bool, seconds: Double = 6) async throws {
        for _ in 0..<Int(seconds * 50) {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for transport state")
        throw CancellationError()
    }

    func testCrossfadePromotesPlayingIncomingOnce() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        var advances = 0
        engine.onAdvanced = { _ in advances += 1 }
        engine.crossfadeEnabled = true
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil({ engine.isCrossfading })
        try await waitUntil({ advances == 1 })
        XCTAssertTrue(engine.isPlaying)
        XCTAssertFalse(engine.isCrossfading)
        XCTAssertGreaterThan(engine.elapsed, 1)
        XCTAssertEqual(engine.duration, 6, accuracy: 0.1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(advances, 1)
    }

    func testFadePauseSeekDisableAndReplacement() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        var advances = 0
        engine.onAdvanced = { _ in advances += 1 }
        engine.crossfadeEnabled = true
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil({ engine.isCrossfading })
        engine.pause()
        let paused = engine.elapsed
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(engine.elapsed, paused, accuracy: 0.25)
        XCTAssertTrue(engine.isCrossfading)
        engine.seek(to: 0)
        XCTAssertFalse(engine.isCrossfading)
        engine.play()
        try await waitUntil({ engine.isCrossfading })
        engine.crossfadeEnabled = false
        XCTAssertFalse(engine.isCrossfading)
        engine.crossfadeEnabled = true
        try await waitUntil({ engine.isCrossfading })
        engine.load(url: second)
        XCTAssertFalse(engine.isCrossfading)
        XCTAssertFalse(engine.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(advances, 0)
    }

    func testReplacingPreloadDuringFadeStartsNewTrackAtZero() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let second = try PlayerTestFixtures.silentAudio(seconds: 6)
        let third = try PlayerTestFixtures.silentAudio(seconds: 10)
        defer {
            for url in [first, second, third] { try? FileManager.default.removeItem(at: url) }
        }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.crossfadeEnabled = true
        engine.load(url: first, nextURL: second, position: 5.5, autoplay: true)
        try await waitUntil { engine.isCrossfading }
        engine.pause()
        let previous = await engine.debugBackendState(prepared: true)
        engine.prepareNext(url: third)
        try await waitUntil { await engine.debugBackendState(prepared: true).isReady }
        let replacement = await engine.debugBackendState(prepared: true)
        XCTAssertNotEqual(replacement.itemID, previous.itemID)
        XCTAssertFalse(engine.isCrossfading)
        XCTAssertTrue(engine.advancePrepared())
        try await waitUntil { !engine.isLoading }
        let current = await engine.debugBackendState()
        XCTAssertEqual(current.itemID, replacement.itemID)
        XCTAssertEqual(current.currentPlaybackTime ?? -1, 0, accuracy: 0.002)
        XCTAssertEqual(current.rate, 0)
        XCTAssertEqual(engine.duration, 10, accuracy: 0.1)
    }

    func testPreparedNextAdvancesWithoutCrossfade() async throws {
        let first = try PlayerTestFixtures.silentAudio(), second = try PlayerTestFixtures.silentAudio(seconds: 4)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        var advances = 0
        engine.onAdvanced = { _ in advances += 1 }
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil({ advances == 1 })
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.duration, 4, accuracy: 0.1)
        XCTAssertFalse(engine.advancePrepared())
        XCTAssertEqual(advances, 1)
    }

    func testShortIncomingSurvivesFadePromotion() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 4), second = try PlayerTestFixtures.silentAudio()
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        var advances = 0, finished = 0
        engine.onAdvanced = { _ in advances += 1 }
        engine.onFinished = { finished += 1 }
        engine.crossfadeEnabled = true
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil({ advances == 1 })
        XCTAssertLessThan(engine.elapsed, 1)
        XCTAssertEqual(engine.duration, 1, accuracy: 0.1)
        try await waitUntil({ finished == 1 })
        XCTAssertEqual(advances, 1)
        XCTAssertFalse(engine.isPlaying)
    }

    func testConfigurableCrossfadeDurationTriggersEarlierAndRespectsGaplessBypass() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 10)
        let second = try PlayerTestFixtures.silentAudio(seconds: 14)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }

        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.crossfadeDuration = 6
        engine.crossfadeEnabled = true
        // At 4.6s remaining (~5.4s elapsed), a 6s crossfade should immediately engage.
        engine.load(url: first, nextURL: second, position: 4.6, autoplay: true)
        try await waitUntil({ engine.isCrossfading })
        XCTAssertTrue(engine.isCrossfading)

        // Same-album gapless preference must bypass conservative crossfade.
        engine.stop()
        let gaplessFirst = PlaybackResource(url: first)
        let gaplessSecond = PlaybackResource(url: second, prefersGaplessTransition: true)
        engine.load(resource: gaplessFirst, next: gaplessSecond, position: 4.6, autoplay: true)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertFalse(engine.isCrossfading)
    }

    func testEnablingCrossfadeOrAutoMixNearTrackEndAdvancesCleanlyWithoutStalling() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 3)
        let second = try PlayerTestFixtures.silentAudio(seconds: 5)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }

        // 1. Toggle Crossfade ON while inside the final 1.2s gapless-armed window.
        do {
            let engine = LocalPlaybackEngine()
            defer { engine.shutdown() }
            var advances = 0
            engine.onAdvanced = { _ in advances += 1 }
            engine.load(url: first, nextURL: second, position: 2.1, autoplay: true)
            try await Task.sleep(for: .milliseconds(250))
            engine.crossfadeDuration = 4
            engine.crossfadeEnabled = true
            try await waitUntil({ advances == 1 }, seconds: 4)
            XCTAssertTrue(engine.isPlaying)
            XCTAssertNil(engine.error)
            XCTAssertEqual(engine.duration, 5, accuracy: 0.15)
        }

        // 2. Toggle AutoMix ON while inside the final 1.2s gapless-armed window.
        do {
            let engine = LocalPlaybackEngine()
            defer { engine.shutdown() }
            var advances = 0
            engine.onAdvanced = { _ in advances += 1 }
            engine.load(url: first, nextURL: second, position: 2.2, autoplay: true)
            try await Task.sleep(for: .milliseconds(250))
            engine.autoMixEnabled = true
            try await waitUntil({ advances == 1 }, seconds: 4)
            XCTAssertTrue(engine.isPlaying)
            XCTAssertNil(engine.error)
            XCTAssertEqual(engine.duration, 5, accuracy: 0.15)
        }
    }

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

    func testRestorationSeeksNativeItemBeforeStartingAndKeepsDisplayedPosition() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 80)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        let position = 67.475
        var samples: [Double] = []
        let record: () -> Void = { [weak engine] in
            if let engine { samples.append(engine.elapsed) }
        }
        engine.onStateChange = record
        engine.onTimeChange = record
        engine.load(url: url, position: position)
        samples.removeAll()
        XCTAssertEqual(engine.elapsed, position, accuracy: 0.001)
        try await waitUntil({ !engine.isLoading })
        XCTAssertNil(engine.error)
        let loadedState = await engine.debugBackendState()
        XCTAssertEqual((loadedState.currentPlaybackTime ?? 0), position, accuracy: 0.002)
        XCTAssertEqual(loadedState.rate, 0)
        XCTAssertTrue(samples.allSatisfy { abs($0 - position) < 0.002 }, "Pending restoration must not publish the item's initial zero time")

        engine.play()
        try await waitUntil({
            let state = await engine.debugBackendState()
            return (state.currentPlaybackTime ?? 0) > position + 0.1
        })
        engine.pause()
        let pausedState = await engine.debugBackendState()
        XCTAssertEqual(engine.elapsed, (pausedState.currentPlaybackTime ?? 0), accuracy: 0.05)
    }

    func testRapidSeeksAndItemReplacementKeepOnlyLatestNativePosition() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 12), second = try PlayerTestFixtures.silentAudio(seconds: 16)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: first)
        try await waitUntil({ !engine.isLoading })
        let original = await engine.debugBackendState().itemID
        for _ in 0..<5 {
            for target in [7.0, 2.0, 9.0, 3.125] { engine.seek(to: target) }
        }
        XCTAssertEqual(engine.elapsed, 3.125, accuracy: 0.001)
        try await waitUntil({ !engine.isLoading })
        XCTAssertNil(engine.error)
        let soughtState = await engine.debugBackendState()
        XCTAssertEqual(soughtState.seekCount, 1)
        XCTAssertEqual((soughtState.currentPlaybackTime ?? 0), 3.125, accuracy: 0.002)
        XCTAssertEqual(engine.elapsed, 3.125, accuracy: 0.002)

        engine.seek(to: 9)
        engine.load(url: second, position: 5.25)
        try await waitUntil({ !engine.isLoading })
        let replacedState = await engine.debugBackendState()
        XCTAssertNotEqual(replacedState.itemID, original)
        XCTAssertNil(engine.error)
        XCTAssertEqual((replacedState.currentPlaybackTime ?? 0), 5.25, accuracy: 0.002)
        XCTAssertEqual(engine.elapsed, 5.25, accuracy: 0.002)
        XCTAssertEqual(engine.duration, 16, accuracy: 0.1)
    }

    func testPauseSeparatesConsecutiveSeekBursts() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: url)
        try await waitUntil { !engine.isLoading }
        engine.seek(to: 1)
        engine.seek(to: 2)
        engine.pause()
        engine.seek(to: 3)
        engine.seek(to: 4)
        XCTAssertEqual(engine.elapsed, 4, accuracy: 0.001)
        let state = await engine.debugBackendState()
        XCTAssertEqual(state.seekCount, 2)
        XCTAssertEqual(state.currentPlaybackTime ?? -1, 4, accuracy: 0.002)
        XCTAssertEqual(state.rate, 0)
        try await waitUntil { !engine.isLoading }
    }

    func testResourceReplacementCapturesNativePositionAndAcceptsLaterSeek() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: url, autoplay: true)
        try await waitUntil({
            let state = await engine.debugBackendState()
            return (state.currentPlaybackTime ?? 0) > 0.47
        })
        let originalState = await engine.debugBackendState()
        let originalID = originalState.itemID
        let before = originalState.currentPlaybackTime ?? 0
        try await engine.replaceResource(url: url, shouldResume: { true })
        let replacementState = await engine.debugBackendState()
        XCTAssertNotEqual(replacementState.itemID, originalID)
        XCTAssertGreaterThanOrEqual((replacementState.currentPlaybackTime ?? 0), before - 0.02,
                                    "Resource handover must not rewind to an earlier periodic sample")
        engine.pause()

        var redirected = false
        engine.onStateChange = { [weak engine] in
            guard let engine, !redirected, engine.isLoading else { return }
            redirected = true
            engine.seek(to: 8.375)
        }
        try await engine.replaceResource(url: url, shouldResume: { false })
        try await waitUntil({ !engine.isLoading })
        XCTAssertTrue(redirected)
        XCTAssertNil(engine.error)
        XCTAssertFalse(engine.isPlaying)
        let finalState = await engine.debugBackendState()
        XCTAssertEqual((finalState.currentPlaybackTime ?? 0), 8.375, accuracy: 0.002)
        XCTAssertEqual(engine.elapsed, 8.375, accuracy: 0.002)
    }

    func testCancelledResourcePreparationAndHandoverKeepCurrentAudioPlaying() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.onStateChange = nil; engine.shutdown() }
        engine.load(url: url, autoplay: true)
        try await waitUntil({
            let state = await engine.debugBackendState()
            return (state.currentPlaybackTime ?? 0) > 0.2
        })
        let originalID = await engine.debugBackendState().itemID
        let discarded = Task { try await engine.replaceResource(url: url, shouldResume: { true }) }
        discarded.cancel()
        do {
            try await discarded.value
            XCTFail("A cancelled candidate must not replace current audio")
        } catch is CancellationError { }
        let afterCancel = await engine.debugBackendState()
        XCTAssertEqual(afterCancel.itemID, originalID)
        let uninterrupted = afterCancel.currentPlaybackTime ?? 0
        try await waitUntil({
            let state = await engine.debugBackendState()
            return (state.currentPlaybackTime ?? 0) > uninterrupted + 0.2
        })

        var replacement: Task<Void, Error>?
        var cancelled = false
        engine.onStateChange = { [weak engine] in
            guard let engine, !cancelled, engine.isLoading else { return }
            cancelled = true
            replacement?.cancel()
        }
        let operation = Task { try await engine.replaceResource(url: url, shouldResume: { true }) }
        replacement = operation
        do {
            try await operation.value
            XCTFail("The superseded resource task must report cancellation")
        } catch is CancellationError { }
        XCTAssertTrue(cancelled)
        let resumedAt = (await engine.debugBackendState().currentPlaybackTime) ?? 0
        try await waitUntil({
            let state = await engine.debugBackendState()
            return (state.currentPlaybackTime ?? 0) > resumedAt + 0.2
        })
        XCTAssertTrue(engine.isPlaying)
        XCTAssertNil(engine.error)
    }

    private func serveAudio(_ file: URL, beforeAudio: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil)
        async throws -> (NWListener, URL) {
        let audio = try Data(contentsOf: file)
        let queue = DispatchQueue(label: "test.delayed-audio")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        let ready = expectation(description: "Loopback audio server is listening")
        server.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        server.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let headers = String(decoding: data ?? Data(), as: UTF8.self).lowercased()
                let rangeHeader = headers.components(separatedBy: "\r\n").first { $0.hasPrefix("range: bytes=") }
                let bounds = rangeHeader?.dropFirst("range: bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                let start = bounds?.first.flatMap { Int($0) } ?? 0
                let requestedEnd = bounds.flatMap { $0.count == 2 ? Int($0[1]) : nil }
                let end = min(requestedEnd ?? audio.count - 1, audio.count - 1)
                let partial = rangeHeader != nil && start >= 0 && start <= end
                let probe = partial && start == 0 && end == 1
                let body = partial ? Data(audio[start...end]) : audio
                let status = partial ? "206 Partial Content" : "200 OK"
                let range = partial ? "Content-Range: bytes \(start)-\(end)/\(audio.count)\r\n" : ""
                let header = "HTTP/1.1 \(status)\r\n\(range)Content-Type: audio/wav\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                let send: @Sendable () -> Void = {
                    if !probe, headers.hasPrefix("get /slow.wav ") {
                        let prefix = body.count / 8
                        connection.send(content: Data(header.utf8) + body.prefix(prefix), completion: .contentProcessed { _ in
                            queue.asyncAfter(deadline: .now() + 2) {
                                connection.send(content: Data(body.dropFirst(prefix)), completion: .contentProcessed { _ in connection.cancel() })
                            }
                        })
                        return
                    }
                    connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
                if !probe, let beforeAudio { beforeAudio(send) }
                else { queue.asyncAfter(deadline: .now() + (probe ? 0 : 0.25), execute: send) }
            }
        }
        server.start(queue: queue)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(server.port)
        return (server, try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)")))
    }

    func testPauseFromOutgoingGenerationStopsAutomaticallyPromotedDeck() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let second = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }
        try await waitUntil { await engine.debugBackendState(prepared: true).isReady }
        let expected = await engine.debugBackendState(prepared: true)
        engine.onAdvanced = { _ in }
        let promoted = await Task { @PlaybackAudioActor in
            backend.player.onEnded?()
            backend.pause(generation: 1, sequence: 4)
            backend.play(generation: 1, sequence: 3)
            return backend.debugState()
        }.value
        XCTAssertEqual(promoted.itemID, expected.itemID)
        XCTAssertEqual(promoted.rate, 0)
    }

    func testOutgoingSeekDoesNotFreezePromotedPlaybackClock() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let second = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }
        let handoff = Mutex<(@Sendable () -> Void)?>(nil)
        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }
        try await waitUntil { await engine.debugBackendState(prepared: true).isReady }
        let expected = await engine.debugBackendState(prepared: true)

        await Task { @PlaybackAudioActor in
            let deliver = backend.onAdvanced
            backend.onAdvanced = { outgoing, incoming, snapshot in
                handoff.withLock { $0 = { deliver?(outgoing, incoming, snapshot) } }
            }
            backend.player.onEnded?()
        }.value

        engine.seek(to: 6)
        let promoted = await engine.debugBackendState()
        XCTAssertEqual(promoted.itemID, expected.itemID)
        XCTAssertLessThan(try XCTUnwrap(promoted.currentPlaybackTime), 3)
        let deliverHandoff = try XCTUnwrap(handoff.withLock { $0 })
        deliverHandoff()

        try await waitUntil { engine.duration == 12 && engine.timelineAnchor.rate > 0 }
        XCTAssertLessThan(engine.elapsed, 3)
        let finished = expectation(description: "Promoted track finishes")
        engine.onFinished = { finished.fulfill() }
        await Task { @PlaybackAudioActor in backend.player.onEnded?() }.value
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertFalse(engine.isPlaying)
    }

    func testMissingPreparedFileFallsBackToPlaybackCompletion() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let missing = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: first) }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }
        engine.load(url: first, nextURL: missing, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }

        let callbacks = Mutex((finished: 0, advanced: 0))
        let (before, after) = await Task { @PlaybackAudioActor in
            backend.onFinished = { _, _ in callbacks.withLock { $0.finished += 1 } }
            backend.onAdvanced = { _, _, _ in callbacks.withLock { $0.advanced += 1 } }
            let before = backend.debugState()
            backend.player.onEnded?()
            return (before, backend.debugState())
        }.value

        XCTAssertEqual(callbacks.withLock { $0.finished }, 1)
        XCTAssertEqual(callbacks.withLock { $0.advanced }, 0)
        XCTAssertEqual(after.itemID, before.itemID)
        XCTAssertEqual(after.rate, 0)
    }

    func testManualAdvanceReloadsFileThatAppearedAfterPreloadWasSkipped() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let next = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: next) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        engine.load(url: first, nextURL: next)
        let skipped = await engine.debugBackendState(prepared: true)
        XCTAssertNil(skipped.itemID)

        try PlayerTestFixtures.silentAudio(at: next, seconds: 3)
        XCTAssertTrue(engine.advancePrepared())
        let current = await engine.debugBackendState()
        XCTAssertNotEqual(current.deckID, skipped.deckID)
        _ = try XCTUnwrap(current.itemID)
        try await waitUntil { !engine.isLoading }
        XCTAssertNil(engine.error)
        XCTAssertEqual(engine.duration, 3, accuracy: 0.1)
    }

    func testNoBackupEOFFromOlderCommandCannotAdvanceAfterPause() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }
        let event = Mutex<(@Sendable () -> Void)?>(nil)
        let finished = expectation(description: "An older EOF must not advance")
        finished.isInverted = true
        engine.onFinished = { finished.fulfill() }
        engine.load(url: file, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }
        await Task { @PlaybackAudioActor in
            let deliver = backend.onFinished
            backend.onFinished = { generation, snapshot in
                event.withLock { $0 = { deliver?(generation, snapshot) } }
            }
            backend.player.onEnded?()
        }.value
        engine.pause()
        let callback = try XCTUnwrap(event.withLock { $0 })
        callback()
        await fulfillment(of: [finished], timeout: 0.3)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.timelineAnchor.rate, 0)
    }

    func testEngineConfigurationNotificationRestoresActiveAndPausedSchedule() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }
        engine.load(url: file, position: 3, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }
        let before = await engine.debugBackendState()
        let restored = expectation(description: "Current engine restarts")
        let didPost = Atomic<Bool>(false)
        let didRecover = Atomic<Bool>(false)
        await Task { @PlaybackAudioActor in
            let deliver = backend.onSnapshot
            backend.onSnapshot = { snapshot in
                deliver?(snapshot)
                if didPost.load(ordering: .relaxed), snapshot.playbackRate > 0,
                   !didRecover.exchange(true, ordering: .relaxed) { restored.fulfill() }
            }
            backend.graph.engine.stop()
            didPost.store(true, ordering: .relaxed)
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: backend.graph.engine)
        }.value
        await fulfillment(of: [restored], timeout: 3)
        let playing = await engine.debugBackendState()
        XCTAssertEqual(playing.itemID, before.itemID)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(playing.currentPlaybackTime), 2.95)
        engine.pause()
        let frozen = await engine.debugBackendState()
        let recoveredPaused = expectation(description: "Paused schedule is restored")
        let didRecoverPaused = Atomic<Bool>(false)
        await Task { @PlaybackAudioActor in
            backend.onSnapshot = { snapshot in
                if snapshot.playbackRate == 0, !didRecoverPaused.exchange(true, ordering: .relaxed) {
                    recoveredPaused.fulfill()
                }
            }
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: backend.graph.engine)
        }.value
        await fulfillment(of: [recoveredPaused], timeout: 3)
        let paused = await engine.debugBackendState()
        XCTAssertEqual(paused.itemID, before.itemID)
        XCTAssertEqual(paused.rate, 0)
        XCTAssertEqual(try XCTUnwrap(paused.currentPlaybackTime), try XCTUnwrap(frozen.currentPlaybackTime), accuracy: 0.05)
    }

    func testLockScreenRateWaitsForResolutionAndBufferedPlayback() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let pendingResponse = Mutex<(@Sendable () -> Void)?>(nil)
        let (server, baseURL) = try await serveAudio(file) { send in
            pendingResponse.withLock { $0 = send }
        }
        defer { server.cancel() }
        let song = LibrarySongItem(id: "netease:12:34", title: "Lock Screen", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true, makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }
        let resolverStarted = expectation(description: "Track resolution is pending")
        var resolved: CheckedContinuation<PlaybackResource, Never>?
        model.configurePlayback(resolveResource: { _ in
            await withCheckedContinuation { continuation in
                resolved = continuation
                resolverStarted.fulfill()
            }
        }, persistenceURL: state)
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off
        model.startCurrent()
        await fulfillment(of: [resolverStarted], timeout: 3)
        let center = MPNowPlayingInfoCenter.default()
        func rate() -> Double? { center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double }
        XCTAssertEqual(rate(), 0)
        XCTAssertFalse(engine.isPlaybackConfirmed)
        let url = baseURL.appendingPathComponent("song.wav")
        resolved?.resume(returning: PlaybackResource(url: url))

        try await waitUntil { pendingResponse.withLock { $0 != nil } && engine.isPlaying }
        XCTAssertTrue(engine.isLoading)
        XCTAssertFalse(engine.isPlaybackConfirmed)
        XCTAssertEqual(rate(), 0)
        let send = try XCTUnwrap(pendingResponse.withLock { $0 })
        send()
        try await waitUntil { engine.isPlaybackConfirmed && rate() == 1 }
        engine.pause()
        XCTAssertEqual(rate(), 0)
    }

    func testSilentNetworkLoadBecomesReadySeeksAndCancelsWithoutStartingOutput() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }
        let remote = baseURL.appendingPathComponent("song.wav")
        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }
        engine.load(url: remote)
        try await waitUntil { !engine.isLoading }
        let ready = await engine.debugBackendState()
        XCTAssertTrue(ready.isReady)
        XCTAssertEqual(ready.rate, 0)
        XCTAssertEqual(try XCTUnwrap(ready.currentPlaybackTime), 0, accuracy: 0.03)
        engine.seek(to: 2.5)
        try await waitUntil { !engine.isLoading }
        let sought = await engine.debugBackendState()
        XCTAssertTrue(sought.isReady)
        XCTAssertEqual(sought.rate, 0)
        XCTAssertEqual(try XCTUnwrap(sought.currentPlaybackTime), 2.5, accuracy: 0.1)
        engine.load(url: remote)
        engine.stop()
        let cancelled = await engine.debugBackendState()
        XCTAssertNil(cancelled.itemID)
        XCTAssertFalse(engine.isLoading)
        XCTAssertNil(engine.error)
    }

    func testEngineStartFailureStopsTransportBeforeHistoryOrClockAdvances() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let graph = SharedAudioGraph(startEngine: { _ in throw CocoaError(.featureUnsupported) })
        let engine = LocalPlaybackEngine(backend: PlaybackAudioBackend(graph: graph), activateSession: { true })
        let song = LibrarySongItem(id: "failure", title: "Failure", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true,
                                    playbackRetryDelays: [.milliseconds(10), .milliseconds(10)],
                                    makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }
        model.configurePlayback(resolveURL: { _ in file }, persistenceURL: state)
        model.startCurrent(at: 2)
        try await waitUntil { model.errorMessage != nil }
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(engine.isPlaybackConfirmed)
        XCTAssertEqual(engine.timelineAnchor.rate, 0)
        XCTAssertEqual(engine.elapsed, 2, accuracy: 0.05)
        XCTAssertEqual(model.errorMessage, NowPlayingModel.unifiedPlaybackErrorMessage)
        model.occurrences.append(.init(song))
        model.currentIndex = 1
        XCTAssertTrue(model.playbackHistory.isEmpty)
    }

    func testDownloadedCurrentStreamHandsOffAtPausedPositionAndKeepsAlreadyLocalFile() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }
        let remote = baseURL.appendingPathComponent("song.wav")
        let song = LibrarySongItem(id: "netease:12:34", title: "Track", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }
        let available = Atomic(false)
        var requests = 0
        model.configurePlayback(resolveResource: { _ in
            requests += 1
            let isAvailable = available.load(ordering: .relaxed)
            return PlaybackResource(url: isAvailable ? file : remote, quality: isAvailable ? "local" : "remote")
        }, persistenceURL: state)
        model.configureOfflineSongs { _ in available.load(ordering: .relaxed) ? song : nil }
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off
        model.startCurrent(at: 2.5)
        await model.waitForResourceResolution()
        try await waitUntil { !engine.isLoading }
        let before = await engine.debugBackendState()
        XCTAssertTrue(engine.isStreamingNetwork)
        XCTAssertEqual(try XCTUnwrap(before.currentPlaybackTime), 2.5, accuracy: 0.12)
        let entryIDs = model.entryIDs

        available.store(true, ordering: .relaxed)
        model.reconcileOfflineAvailability()
        await model.waitForResourceResolution()
        let after = await engine.debugBackendState()
        XCTAssertFalse(engine.isStreamingNetwork)
        XCTAssertNotEqual(before.itemID, after.itemID)
        XCTAssertEqual(try XCTUnwrap(after.currentPlaybackTime), 2.5, accuracy: 0.12)
        XCTAssertEqual(after.rate, 0)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.entryIDs, entryIDs)
        XCTAssertEqual(model.actualQuality, "local")
        XCTAssertEqual(requests, 2)

        available.store(false, ordering: .relaxed)
        model.reconcileOfflineAvailability()
        available.store(true, ordering: .relaxed)
        model.reconcileOfflineAvailability()
        await model.waitForResourceResolution()
        let retained = await engine.debugBackendState()
        XCTAssertEqual(retained.itemID, after.itemID)
        XCTAssertEqual(requests, 2)
    }

    func testDelayedRemoteAudioStartsAndRestoresItsPosition() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }
        let url = baseURL.appendingPathComponent("song.wav")
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        for position in [0.0, 3.0] {
            engine.load(url: url, position: position, autoplay: true)
            try await waitUntil {
                let state = await engine.debugBackendState()
                return !engine.isLoading && (state.currentPlaybackTime ?? 0) > position + 0.1
            }
            XCTAssertNil(engine.error)
            engine.stop()
        }
    }

    func testOnlinePreloadUsesBufferedDeckForNaturalAndManualAdvance() async throws {
        let suite = "PlayerEngineTests.AutoMix.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let file = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }
        let songs = ["netease:12:1", "netease:12:2", "netease:12:3"].map {
            LibrarySongItem(id: $0, title: $0, artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        }
        for (manual, fade) in [(true, false), (false, false), (false, true)] {
            let queueFile = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defaults.set(false, forKey: AppDefaultsKey.autoMixEnabled)
            let engine = LocalPlaybackEngine()
            let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults, makeAudioEngine: { engine })
            defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: queueFile) }
            var requests: [String] = []
            model.configurePlayback(resolveResource: { id in
                requests.append(id)
                let path = manual && id == songs[0].id ? "slow.wav" : "song.wav"
                return PlaybackResource(url: baseURL.appendingPathComponent(path), quality: id)
            }, persistenceURL: queueFile)
            model.restoreOnlineIdentity(ownerID: "12")
            model.repeatMode = .off
            if fade { model.toggleCrossfade() }
            model.play(Array(songs.prefix(2)), from: "test", shuffled: false)
            if manual {
                try await waitUntil { engine.isPlaybackConfirmed }
                XCTAssertEqual(requests, [songs[0].id], "The current song has less than one second buffered")
            }
            try await waitUntil { await engine.debugBackendState(prepared: true).isReady }
            let standby = await engine.debugBackendState(prepared: true)
            XCTAssertEqual(standby.rate, 0)
            XCTAssertEqual(standby.currentPlaybackTime ?? 0, 0, accuracy: 0.01)
            if manual {
                model.appendLater([songs[2]])
                model.prepareNext()
                model.skipForward()
            } else if fade {
                XCTAssertFalse(engine.crossfadeEnabled)
                XCTAssertFalse(engine.isCrossfading)
            }
            try await waitUntil({ model.currentIndex == 1 && engine.isPlaybackConfirmed }, seconds: 10)
            let active = await engine.debugBackendState()
            XCTAssertEqual(standby.itemID, active.itemID)
            XCTAssertEqual(standby.deckID, active.deckID)
            XCTAssertEqual(requests.filter { $0 == songs[1].id }.count, 1)
            XCTAssertEqual(model.actualQuality, songs[1].id)
            XCTAssertLessThan(engine.elapsed, 0.5)
        }
    }

    @MainActor func testRemoteStreamAttachesStandardFormatSourceNodeWithoutCrashing() async throws {
        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }
        engine.load(url: URL(string: "https://example.invalid/stream.mp3")!, autoplay: true)
        try await waitUntil({
            let state = await engine.debugBackendState()
            return state.itemID != nil
        })
        try await Task.sleep(for: .milliseconds(100))
        engine.stop()
    }

    func testTimelineAnchorAdvancesWithoutMainThreadTickStorm() async throws {
        let url = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = LocalPlaybackEngine()
        defer { engine.shutdown() }
        var timeCallbacks = 0
        engine.onTimeChange = { timeCallbacks += 1 }
        engine.load(url: url, autoplay: true)
        try await waitUntil({ engine.isPlaying && !engine.isLoading && engine.timelineAnchor.rate > 0 })
        let callbacksAfterStart = timeCallbacks
        let startElapsed = engine.elapsed
        try await Task.sleep(for: .milliseconds(450))
        let laterElapsed = engine.elapsed
        XCTAssertGreaterThan(laterElapsed, startElapsed + 0.3, "Timeline anchor must advance elapsed smoothly")
        XCTAssertLessThanOrEqual(timeCallbacks - callbacksAfterStart, 3, "Main thread must not receive 60Hz tick storms")
    }

    func testCorruptFileFailureDuringAutoplayActivationPublishesErrorSnapshot() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let corrupt = root.appendingPathComponent("broken.wav")
        try Data("broken".utf8).write(to: corrupt)

        let activation = SessionActivation()
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { try await activation.activate() })
        defer { engine.shutdown() }

        let heldErrorSnapshot = Mutex<(@Sendable () -> Void)?>(nil)
        _ = await engine.debugBackendState()
        await Task { @PlaybackAudioActor in
            let deliver = backend.onSnapshot
            backend.onSnapshot = { snapshot in
                let held = heldErrorSnapshot.withLock { slot -> Bool in
                    guard snapshot.error != nil, slot == nil else { return false }
                    slot = { deliver?(snapshot) }
                    return true
                }
                if held { return }
                deliver?(snapshot)
            }
        }.value

        engine.load(url: corrupt, autoplay: true)
        try await waitUntil({ await activation.count == 1 && heldErrorSnapshot.withLock({ $0 != nil }) })

        // Complete session activation before the sequence-S error snapshot arrives on MainActor,
        // advancing commandSequence to S+1 so the earlier failure snapshot is dropped.
        try await activation.complete()
        let deliverStaleError = try XCTUnwrap(heldErrorSnapshot.withLock { $0 })
        deliverStaleError()

        try await waitUntil({ engine.error != nil && !engine.isPlaying && !engine.isLoading })
        XCTAssertNotNil(engine.error)
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isLoading)
    }

    func testNetworkQualitySwitchKeepsCurrentTrackUninterruptedAndRefreshesNextPreload() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }

        let songs = ["netease:12:1", "netease:12:2"].map {
            LibrarySongItem(id: $0, title: $0, artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        }
        let queueFile = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: queueFile) }

        let activeQuality = Mutex("lossless")
        var requests: [(String, String)] = []
        model.configurePlayback(resolveResource: { id in
            let quality = activeQuality.withLock { $0 }
            requests.append((id, quality))
            return PlaybackResource(
                url: baseURL.appendingPathComponent("song-\(quality).wav"),
                quality: quality
            )
        }, persistenceURL: queueFile)
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off
        model.play(songs, from: "test", shuffled: false)

        try await waitUntil { engine.isPlaybackConfirmed }
        try await waitUntil { await engine.debugBackendState(prepared: true).isReady }
        let activeBefore = await engine.debugBackendState()
        let preparedBefore = await engine.debugBackendState(prepared: true)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertEqual(requests.filter { $0.0 == songs[0].id }.count, 1)
        XCTAssertEqual(requests.filter { $0.0 == songs[1].id }.map(\.1), ["lossless"])

        // Automatic network quality change must keep Song 1 playing uninterrupted and re-prepare Song 2.
        activeQuality.withLock { $0 = "standard" }
        model.reloadPreparedNextResource()

        try await waitUntil {
            let preparedNow = await engine.debugBackendState(prepared: true)
            return preparedNow.isReady && preparedNow.itemID != preparedBefore.itemID
        }
        let activeAfter = await engine.debugBackendState()
        XCTAssertEqual(activeAfter.itemID, activeBefore.itemID, "Current playing track must not be reloaded")
        XCTAssertEqual(requests.filter { $0.0 == songs[0].id }.count, 1)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertEqual(requests.filter { $0.0 == songs[1].id }.map(\.1), ["lossless", "standard"])

        model.skipForward()
        try await waitUntil { model.currentIndex == 1 && engine.isPlaybackConfirmed }
        XCTAssertEqual(model.actualQuality, "standard")
    }

    func testManualRemoteResourceReplacementBuffersDirectlyAtCurrentPosition() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, baseURL) = try await serveAudio(file)
        defer { server.cancel() }

        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }
        let firstURL = baseURL.appendingPathComponent("lossless.wav")
        let secondURL = baseURL.appendingPathComponent("hires.wav")

        engine.load(url: firstURL, position: 3.25, autoplay: false)
        try await waitUntil { !engine.isLoading }
        let pausedBefore = await engine.debugBackendState()
        try await engine.replaceResource(PlaybackResource(url: secondURL, quality: "hires"), shouldResume: { false })
        try await waitUntil { !engine.isLoading }
        let pausedAfter = await engine.debugBackendState()
        XCTAssertNotEqual(pausedAfter.itemID, pausedBefore.itemID)
        XCTAssertEqual(pausedAfter.seekCount, 0, "Paused remote replacement must load directly at target position without a second seek")
        XCTAssertEqual(try XCTUnwrap(pausedAfter.currentPlaybackTime), 3.25, accuracy: 0.12)
        XCTAssertNil(engine.error)
    }

    func testAlreadyFinishedPromotedTrackTriggersFinishWhenOnAdvancedCallsPrepareNext() async throws {
        let first = try PlayerTestFixtures.silentAudio(seconds: 8)
        let second = try PlayerTestFixtures.silentAudio(seconds: 1)
        let third = try PlayerTestFixtures.silentAudio(seconds: 6)
        defer {
            for url in [first, second, third] { try? FileManager.default.removeItem(at: url) }
        }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend)
        defer { engine.shutdown() }

        var advances = 0
        var finished = 0
        engine.onAdvanced = { [weak engine] _ in
            advances += 1
            // Synchronously mirrors NowPlayingModel.handleEngineAdvanced calling prepareNext,
            // which increments commandSequence before the promoted track's completion runs.
            engine?.prepareNext(url: third)
        }
        engine.onFinished = { finished += 1 }

        engine.load(url: first, nextURL: second, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed }
        try await waitUntil { await engine.debugBackendState(prepared: true).isReady }

        let alreadyEnded = await Task { @PlaybackAudioActor in
            backend.incoming.seek(to: 1)
            let ended = backend.incoming.hasFinishedPlayback
            backend.finishAutomaticHandoff()
            return ended
        }.value
        XCTAssertTrue(alreadyEnded)

        try await waitUntil { advances == 1 && finished == 1 }
        XCTAssertEqual(advances, 1)
        XCTAssertEqual(finished, 1)
        XCTAssertFalse(engine.isPlaying)
        let current = await engine.debugBackendState()
        XCTAssertEqual(current.rate, 0)
        let prepared = await engine.debugBackendState(prepared: true)
        XCTAssertNil(prepared.itemID)
    }
}
