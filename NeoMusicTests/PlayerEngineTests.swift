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
}
