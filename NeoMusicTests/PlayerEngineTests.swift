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
    func waitUntil(_ predicate: @MainActor () async -> Bool, seconds: Double = 6) async throws {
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

    // MARK: - Phase 3b: Playback Sub-State Machine Value-Type & Mid-Transition Invariants

    func testPlaybackSubStateMachineValueTypeInvariants() async {
        // 1. OutputHoldState mutual exclusion, pause-position preservation, epoch invalidation & task cleanup.
        var hold = OutputHoldState()
        XCTAssertTrue(hold.isIdle)
        XCTAssertFalse(hold.isFadingOutToPause)
        XCTAssertFalse(hold.isHoldingPausedOutput)

        var fadeInTask: Task<Void, Never>?
        var fadeInEpoch: UInt64 = 0
        hold.beginFadeIn { epoch in
            fadeInEpoch = epoch
            let task = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
            fadeInTask = task
            return task
        }
        XCTAssertEqual(hold.phase, .fadingIn(epoch: fadeInEpoch))
        XCTAssertTrue(hold.matchesFadeEpoch(fadeInEpoch))
        XCTAssertNil(hold.reportedPausePosition)

        var fadeOutTask: Task<Void, Never>?
        var fadeOutEpoch: UInt64 = 0
        hold.beginFadeOutToPause(pausePosition: 12.5) { epoch in
            fadeOutEpoch = epoch
            let task = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
            fadeOutTask = task
            return task
        }
        XCTAssertTrue(fadeInTask?.isCancelled == true, "Starting pause fade must cancel prior fade-in task")
        XCTAssertFalse(hold.matchesFadeEpoch(fadeInEpoch))
        XCTAssertTrue(hold.isFadingOutToPause)
        XCTAssertFalse(hold.isHoldingPausedOutput)
        XCTAssertEqual(hold.reportedPausePosition, 12.5)

        // Repeated pause fade preserves the original fadePausePosition instead of drifting.
        hold.beginFadeOutToPause(pausePosition: 14.0) { _ in
            Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        }
        XCTAssertTrue(fadeOutTask?.isCancelled == true)
        XCTAssertEqual(hold.fadePausePosition, 12.5)

        let standbyTask = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        hold.enterHeldPause(position: 12.75, standbyTask: standbyTask)
        XCTAssertFalse(hold.isFadingOutToPause)
        XCTAssertTrue(hold.isHoldingPausedOutput)
        XCTAssertEqual(hold.heldPausePosition, 12.75)
        XCTAssertEqual(hold.reportedPausePosition, 12.75)

        let released = hold.releaseHeldPause()
        XCTAssertTrue(released.wasHolding)
        XCTAssertEqual(released.position, 12.75)
        XCTAssertTrue(standbyTask.isCancelled)
        XCTAssertTrue(hold.isIdle)
        XCTAssertNil(hold.reportedPausePosition)

        let warmTask = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        hold.enterWarmStandby(standbyTask: warmTask)
        XCTAssertEqual(hold.phase, .warmStandby)
        let priorPhase = hold.resetToIdle()
        XCTAssertEqual(priorPhase, .warmStandby)
        XCTAssertTrue(warmTask.isCancelled)
        XCTAssertTrue(hold.isIdle)
        XCTAssertFalse(hold.hasActiveTasks)

        // 2. TransitionPhase mutual exclusion across AutoMix, Crossfade, and Gapless.
        var phase = TransitionPhase.idle
        XCTAssertTrue(phase.isIdle)
        XCTAssertFalse(phase.isCrossfading)
        XCTAssertFalse(phase.isGaplessArmed)

        let planID = UUID()
        let wrongPlanID = UUID()
        let planningTask = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        phase.beginAutoMixPlanning(id: planID, task: planningTask)
        XCTAssertTrue(phase.isAutoMixPlanning)
        XCTAssertTrue(phase.hasAutoMixState)
        XCTAssertFalse(phase.matchesPlanningID(wrongPlanID))

        let plan = AutoMixTransitionPlan(
            kind: .smart,
            outgoingStartTime: 10,
            incomingStartTime: 2,
            duration: 4,
            outgoingEndPlaybackRate: 1.05,
            incomingStartPlaybackRate: 0.95
        )
        XCTAssertFalse(phase.completeAutoMixPlanning(id: wrongPlanID, plan: plan, access: []))
        XCTAssertTrue(phase.completeAutoMixPlanning(id: planID, plan: plan, access: []))
        XCTAssertNotNil(phase.autoMixPlan)
        XCTAssertNil(phase.mixStartHostTime)
        XCTAssertFalse(phase.isCrossfading)

        XCTAssertNotNil(phase.armAutoMix(startHostTime: 42_000))
        XCTAssertTrue(phase.isAutoMixArmed)
        XCTAssertFalse(phase.isCrossfading)
        XCTAssertEqual(phase.mixStartHostTime, 42_000)

        phase.enterAutoMixCrossfading()
        XCTAssertTrue(phase.isAutoMixCrossfading)
        XCTAssertTrue(phase.isCrossfading)
        let handoff = AutoMixHandoff(
            startedAt: 1.0,
            outgoingFraction: 0.5,
            incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 2.0, hostTimestamp: 1.0, rate: 0.95, duration: 10.0)
        )
        phase.setAutoMixHandoff(handoff)
        XCTAssertEqual(phase.mixHandoff, handoff)
        let recovery = phase.recordAutoMixRecoveryIfNeeded(hostTime: 50_000, progress: 0.6)
        XCTAssertEqual(recovery, AutoMixRecoveryState(hostTime: 50_000, progress: 0.6))

        // Arming Gapless while planning cancels the planning task and leaves only Gapless active.
        let planningTask2 = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
        phase.beginAutoMixPlanning(id: UUID(), task: planningTask2)
        phase.armGapless(startHostTime: 88_000)
        XCTAssertTrue(planningTask2.isCancelled)
        XCTAssertTrue(phase.isGaplessArmed)
        XCTAssertEqual(phase.gaplessStart, 88_000)
        XCTAssertFalse(phase.gaplessOutgoingEnded)
        XCTAssertNil(phase.autoMixPlan)
        XCTAssertFalse(phase.isCrossfading)
        phase.markGaplessOutgoingEnded()
        XCTAssertTrue(phase.gaplessOutgoingEnded)
        // resetAutoMixToIdle must NOT clobber an armed Gapless handoff.
        XCTAssertNil(phase.resetAutoMixToIdle())
        XCTAssertTrue(phase.isGaplessArmed)

        phase.beginCrossfade(startElapsed: 5.5)
        XCTAssertTrue(phase.isStandardCrossfading)
        XCTAssertTrue(phase.isCrossfading)
        XCTAssertEqual(phase.fadeStart, 5.5)
        XCTAssertFalse(phase.isGaplessArmed)
        _ = phase.resetToIdle()
        XCTAssertTrue(phase.isIdle)
        XCTAssertNil(phase.fadeStart)
        XCTAssertNil(phase.mixHandoff)

        // 3. DeckReplacementState single-candidate invariant, abort tracking, and vocal restore cancellation.
        await Task { @PlaybackAudioActor in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let deckA = StreamingPlaybackDeck(graph: graph)
            let deckB = StreamingPlaybackDeck(graph: graph)
            defer { deckA.clear(); deckB.clear() }

            var replacement = DeckReplacementState()
            XCTAssertTrue(replacement.isIdle)
            XCTAssertNil(replacement.begin(candidate: deckA, expectedGeneration: 1, isCrossfading: true))
            XCTAssertTrue(replacement.isActiveCandidate(deckA))
            XCTAssertFalse(replacement.commit(candidate: deckB))

            let displaced = replacement.begin(candidate: deckB, expectedGeneration: 1, isCrossfading: true)
            XCTAssertTrue(displaced === deckA, "Beginning a new replacement must displace the previous candidate")
            XCTAssertTrue(replacement.isActiveCandidate(deckB))

            let invalidated = replacement.invalidate(byTransport: true)
            XCTAssertTrue(invalidated === deckB)
            XCTAssertTrue(replacement.isIdle)
            XCTAssertEqual(replacement.lastAbortReason, .interruptedByTransport)

            let vocalTask = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(10)) }
            replacement.startVocalRestore(vocalTask)
            XCTAssertTrue(replacement.hasActiveVocalRestore)
            _ = replacement.begin(candidate: deckA, expectedGeneration: 2, isCrossfading: false)
            let cleared = replacement.reset()
            XCTAssertTrue(cleared === deckA)
            XCTAssertTrue(vocalTask.isCancelled)
            XCTAssertTrue(replacement.isIdle)
            XCTAssertFalse(replacement.hasActiveVocalRestore)
            XCTAssertEqual(replacement.lastAbortReason, .none)
        }.value
    }

    func testMidCrossfadePauseResumeAndSeekReturnBackendSubStatesToCleanIdle() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("xf_a.wav"), seconds: 6)
        let second = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("xf_b.wav"), seconds: 6)

        let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Float, Float, Float) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.setCrossfadeEnabled(true, sequence: 1)
            backend.setCrossfadeDuration(2.0, sequence: 2)
            backend.load(
                resource: PlaybackResource(url: first, quality: "lossless", songID: "xf-a"),
                next: PlaybackResource(url: second, quality: "lossless", songID: "xf-b"),
                position: 3.6,
                generation: 1,
                sequence: 3
            )
            backend.play(generation: 1, sequence: 4)
            try await backend.player.waitUntilReady()
            try await backend.incoming.waitUntilReady()

            for _ in 0..<150 where !backend.transitionPhase.isStandardCrossfading {
                backend.updateFade(elapsed: backend.player.currentPlaybackTime, duration: 6.0)
                try await Task.sleep(for: .milliseconds(15))
            }
            let enteredCrossfade = backend.transitionPhase.isStandardCrossfading

            // Smooth pause mid-crossfade -> quick resume -> seek must converge all sub-states cleanly.
            backend.pause(generation: 1, sequence: 5)
            try await Task.sleep(for: .milliseconds(12))
            backend.play(generation: 1, sequence: 6)
            for _ in 0..<60 where !backend.outputHoldState.isIdle {
                try await Task.sleep(for: .milliseconds(10))
            }
            backend.seek(to: 1.0, generation: 1, sequence: 7)
            try await backend.player.waitUntilReady()
            for _ in 0..<60 where !backend.outputHoldState.isIdle {
                try await Task.sleep(for: .milliseconds(10))
            }

            return (
                enteredCrossfade,
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.deckReplacementState.isIdle,
                backend.player.volume,
                backend.incoming.volume,
                backend.graph.outputVolume
            )
        }.value

        XCTAssertTrue(result.0, "Expected backend to enter .crossfading before pause/resume/seek interruption")
        XCTAssertTrue(result.1, "TransitionPhase must return to idle after mid-crossfade seek")
        XCTAssertTrue(result.2, "OutputHoldState must settle back to idle after pause/resume/seek")
        XCTAssertTrue(result.3, "DeckReplacementState must remain idle")
        XCTAssertEqual(result.4, 1.0, accuracy: 0.001, "Outgoing deck volume must restore to 1.0")
        XCTAssertEqual(result.5, 0.0, accuracy: 0.001, "Incoming deck volume must reset to 0.0")
        XCTAssertGreaterThanOrEqual(result.6, 0.99, "Output volume must be fully restored after mid-crossfade resume")
    }

    func testMediaServicesWereResetRecoversAllSubStatesGraphAndSingAlongVocalLevel() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent("MediaReset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func writePCM(name: String, seconds: Double, channels: UInt16, sampleRate: UInt32) throws -> URL {
            let url = root.appendingPathComponent(name)
            let frames = Int((seconds * Double(sampleRate)).rounded())
            let blockAlign = Int(channels) * 2
            let byteRate = sampleRate * UInt32(blockAlign)
            let dataBytes = UInt32(frames * blockAlign)
            var data = Data(capacity: 44 + Int(dataBytes))
            data.append(Data("RIFF".utf8))
            var chunkSize = UInt32(36 + dataBytes).littleEndian
            data.append(Data(bytes: &chunkSize, count: 4))
            data.append(Data("WAVEfmt ".utf8))
            var fmtSize = UInt32(16).littleEndian
            data.append(Data(bytes: &fmtSize, count: 4))
            var audioFormat = UInt16(1).littleEndian
            data.append(Data(bytes: &audioFormat, count: 2))
            var ch = channels.littleEndian
            data.append(Data(bytes: &ch, count: 2))
            var sr = sampleRate.littleEndian
            data.append(Data(bytes: &sr, count: 4))
            var br = byteRate.littleEndian
            data.append(Data(bytes: &br, count: 4))
            var ba = UInt16(blockAlign).littleEndian
            data.append(Data(bytes: &ba, count: 2))
            var bps = UInt16(16).littleEndian
            data.append(Data(bytes: &bps, count: 2))
            data.append(Data("data".utf8))
            var ds = dataBytes.littleEndian
            data.append(Data(bytes: &ds, count: 4))
            var samples = [Int16](repeating: 0, count: frames * Int(channels))
            for frame in 0..<frames {
                let phase = 2.0 * Double.pi * 440.0 * Double(frame) / Double(sampleRate)
                let sample = Int16(max(-32767, min(32767, (sin(phase) * 0.3 * 32767.0).rounded()))).littleEndian
                for channel in 0..<Int(channels) {
                    samples[frame * Int(channels) + channel] = sample
                }
            }
            samples.withUnsafeBytes { data.append(contentsOf: $0) }
            try data.write(to: url)
            return url
        }

        let singAlong4ch = try writePCM(name: "sing_4ch.wav", seconds: 8.0, channels: 4, sampleRate: 48_000)
        let stereoA = try writePCM(name: "stereo_a.wav", seconds: 8.0, channels: 2, sampleRate: 48_000)
        let stereoB = try writePCM(name: "stereo_b.wav", seconds: 8.0, channels: 2, sampleRate: 48_000)

        // Case 1: Backend rebuildAfterMediaServicesReset during active 4-channel sing-along playback
        // with custom vocal level, active replaceResource candidate, and prepared next track.
        do {
            let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Bool, Bool, Bool, Float?, String?, String?, Double?, Double?) in
                let backend = PlaybackAudioBackend()
                backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
                defer { backend.shutdown() }

                let singResource = PlaybackResource(
                    url: singAlong4ch,
                    quality: "exhigh",
                    songID: "sing-reset",
                    disablesAutoMix: true,
                    channelMix: .fourChannelSingAlong(initialVocalLevel: 0.4)
                )
                let nextResource = PlaybackResource(
                    url: stereoB,
                    quality: "lossless",
                    songID: "next-reset",
                    prefersGaplessTransition: true
                )
                backend.load(resource: singResource, next: nextResource, position: 0.8, generation: 1, sequence: 1)
                backend.setSingAlongVocalLevel(0.18, vocalSequence: 1)
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                try await backend.incoming.waitUntilReady()
                try await Task.sleep(for: .milliseconds(100))

                let oldGraphID = ObjectIdentifier(backend.graph)
                let oldPlayerID = ObjectIdentifier(backend.player)

                let replaceTask = Task { @PlaybackAudioActor in
                    try await backend.replaceResource(
                        resource: PlaybackResource(url: stereoA, quality: "lossless", songID: "sing-reset"),
                        expectedGeneration: 1,
                        nextGeneration: 2,
                        sequence: 3,
                        fallbackElapsed: 0.8,
                        fadesTransition: true,
                        onSwapped: { _ in true }
                    )
                }
                for _ in 0..<200 where !backend.deckReplacementState.isActive {
                    try await Task.sleep(for: .milliseconds(2))
                }
                let sawActiveCandidate = backend.deckReplacementState.isActive

                backend.rebuildAfterMediaServicesReset(sequence: 4)

                var replaceCancelled = false
                do {
                    _ = try await replaceTask.value
                } catch is CancellationError {
                    replaceCancelled = true
                }

                let rebuiltGraph = ObjectIdentifier(backend.graph) != oldGraphID
                let rebuiltPlayer = ObjectIdentifier(backend.player) != oldPlayerID
                let subStatesIdle = backend.outputHoldState.isIdle
                    && backend.transitionPhase.isIdle
                    && backend.deckReplacementState.isIdle
                    && !backend.deckReplacementState.hasActiveVocalRestore

                try await backend.player.waitUntilReady()
                let restoredVocalLevel = backend.player.activeVocalLevel
                let currentSongID = backend.currentResource?.songID
                let preparedSongID = backend.preparedResource?.songID

                // Resuming playback on the freshly rebuilt graph must advance cleanly without errors.
                backend.play(generation: 1, sequence: 5)
                let posAfterResume = backend.player.currentPlaybackTime
                var posLater = posAfterResume
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(15))
                    posLater = backend.player.currentPlaybackTime
                    if let posAfterResume, let posLater, posLater > posAfterResume + 0.05 {
                        break
                    }
                }
                let healthyPlayback = backend.isPlaying && backend.player.error == nil

                return (
                    sawActiveCandidate,
                    replaceCancelled,
                    rebuiltGraph,
                    rebuiltPlayer,
                    subStatesIdle,
                    healthyPlayback,
                    backend.player.isLoading == false,
                    restoredVocalLevel,
                    currentSongID,
                    preparedSongID,
                    posAfterResume,
                    posLater
                )
            }.value

            XCTAssertTrue(result.0, "Expected active replaceResource candidate before media services reset")
            XCTAssertTrue(result.1, "Media services reset must cancel in-flight replaceResource cleanly")
            XCTAssertTrue(result.2, "rebuildAfterMediaServicesReset must replace SharedAudioGraph")
            XCTAssertTrue(result.3, "rebuildAfterMediaServicesReset must rebuild StreamingPlaybackDeck instances")
            XCTAssertTrue(result.4, "All 3 sub-state machines (OutputHoldState, TransitionPhase, DeckReplacementState) must be idle after reset")
            XCTAssertEqual(try XCTUnwrap(result.7), 0.18, accuracy: 0.001, "Sing-along currentVocalLevel must be restored onto the rebuilt deck")
            XCTAssertEqual(result.8, "sing-reset", "Current sing-along resource must be preserved across reset")
            XCTAssertEqual(result.9, "next-reset", "Prepared next resource must be restored across reset")
            XCTAssertTrue(result.5 && result.6, "Playback on rebuilt graph must resume cleanly without error or stuck loading")
            let resumed = try XCTUnwrap(result.10)
            let later = try XCTUnwrap(result.11)
            XCTAssertGreaterThan(resumed, 0.5, "Rebuilt deck must resume near saved playback position")
            XCTAssertGreaterThan(later, resumed + 0.05, "Rebuilt deck clock must advance smoothly after resume")
        }

        // Case 2: End-to-end LocalPlaybackEngine receiving AVAudioSession.mediaServicesWereResetNotification
        // during an active AutoMix crossfade must rebuild the graph, clear stale handoff/transition state,
        // and automatically resume playback cleanly.
        do {
            let backend = PlaybackAudioBackend { _, _, _, _, _ in
                AutoMixTransitionPlan(
                    kind: .smart,
                    outgoingStartTime: 1.0,
                    incomingStartTime: 0.5,
                    duration: 4.0,
                    outgoingEndPlaybackRate: 1.0,
                    incomingStartPlaybackRate: 0.94,
                    styleID: .bassSwap
                )
            }
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }

            engine.autoMixEnabled = true
            engine.load(url: stereoA, nextURL: stereoB, songID: "am-reset-a", nextSongID: "am-reset-b", autoplay: true)

            var enteredCrossfade = false
            for _ in 0..<250 {
                enteredCrossfade = await Task { @PlaybackAudioActor in
                    backend.transitionPhase.isAutoMixCrossfading
                        && (backend.player.currentPlaybackTime ?? 0) >= 1.15
                }.value
                if enteredCrossfade { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(enteredCrossfade, "Expected active AutoMix crossfade past outgoingStartTime before posting mediaServicesWereResetNotification")

            let oldGraphID = await Task { @PlaybackAudioActor in ObjectIdentifier(backend.graph) }.value
            NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)

            var recovered = false
            for _ in 0..<200 {
                let currentGraphID = await Task { @PlaybackAudioActor in ObjectIdentifier(backend.graph) }.value
                if currentGraphID != oldGraphID, engine.isPlaying, engine.isPlaybackConfirmed, !engine.isLoading {
                    recovered = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(recovered, "LocalPlaybackEngine must rebuild graph and automatically resume after mediaServicesWereResetNotification")
            XCTAssertNil(engine.error)
            XCTAssertNil(engine.autoMixHandoff, "Stale autoMixHandoff must be cleared on media services reset")
            XCTAssertFalse(engine.isCrossfading)

            let elapsedBefore = engine.elapsed
            try await Task.sleep(for: .milliseconds(220))
            XCTAssertGreaterThan(engine.elapsed, elapsedBefore + 0.05, "Recovered playback must continue advancing elapsed time")

            let subStates = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool) in
                (
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle,
                    !backend.transitionPhase.isCrossfading
                )
            }.value
            XCTAssertTrue(subStates.0, "OutputHoldState must be idle after media services reset recovery")
            XCTAssertTrue(subStates.1, "DeckReplacementState must be idle after media services reset recovery")
            XCTAssertTrue(subStates.2, "Stale AutoMix crossfade must be cleared after media services reset")
        }

        // Case 3: Paused LocalPlaybackEngine during OutputHoldState receiving mediaServicesWereResetNotification
        // must stay paused (not stuck or auto-resumed), clear OutputHoldState, rebuild graph, and allow clean play().
        do {
            let backend = PlaybackAudioBackend()
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }

            engine.load(url: stereoA, autoplay: true)
            for _ in 0..<150 where !engine.isPlaybackConfirmed {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(engine.isPlaybackConfirmed)

            engine.pause()
            try await Task.sleep(for: .milliseconds(10))
            let oldGraphID = await Task { @PlaybackAudioActor in ObjectIdentifier(backend.graph) }.value

            NotificationCenter.default.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
            for _ in 0..<150 {
                let rebuilt = await Task { @PlaybackAudioActor in
                    ObjectIdentifier(backend.graph) != oldGraphID && backend.outputHoldState.isIdle
                }.value
                if rebuilt { break }
                try await Task.sleep(for: .milliseconds(20))
            }

            let pausedSubStates = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Bool) in
                (
                    ObjectIdentifier(backend.graph) != oldGraphID,
                    !backend.isPlaying,
                    backend.outputHoldState.isIdle,
                    backend.transitionPhase.isIdle,
                    backend.deckReplacementState.isIdle
                )
            }.value
            XCTAssertTrue(pausedSubStates.0, "Graph must rebuild when reset occurs while paused/held")
            XCTAssertTrue(pausedSubStates.1, "Paused engine must stay paused after media services reset")
            XCTAssertTrue(pausedSubStates.2, "OutputHoldState must clear to idle on reset")
            XCTAssertTrue(pausedSubStates.3, "TransitionPhase must be idle on reset")
            XCTAssertTrue(pausedSubStates.4, "DeckReplacementState must be idle on reset")
            XCTAssertFalse(engine.isPlaying)

            engine.play()
            for _ in 0..<150 where !engine.isPlaybackConfirmed {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(engine.isPlaying && engine.isPlaybackConfirmed, "Manual play() after paused media services reset must succeed cleanly")
            XCTAssertNil(engine.error)
        }
    }
}
