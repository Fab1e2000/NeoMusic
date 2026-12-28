import XCTest
import FrontAMCore
import FrontAMPages
import FrontAMPlayer
import AVFoundation
import MediaPlayer
import UIKit
@testable import NeoMusic

extension PlaybackTests {
    func testPauseMicroFadeCompletesAcrossConcurrentPrepareNextAndEntersStandby() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 8)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: songA, autoplay: true)
        for _ in 0..<150 {
            if engine.isPlaybackConfirmed {
                let masterVolume = await Task { @PlaybackAudioActor in
                    backend.graph.masterVolume
                }.value
                if masterVolume >= 0.99 { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Trigger pause and immediately bump backend latestSequence mid-micro-fade via prepareNext & crossfadeDuration.
        engine.pause()
        try await Task.sleep(for: .milliseconds(6))
        engine.prepareNext(url: songB)
        engine.crossfadeDuration = 5

        // After the 34ms micro-fade finishes, output must be silenced in warm standby (engine still running).
        var enteredWarmStandby = false
        for _ in 0..<40 {
            let state = await Task { @PlaybackAudioActor in
                (
                    backend.player.rate,
                    backend.graph.outputVolume,
                    backend.graph.engine.isRunning,
                    backend.graph.engine.isInManualRenderingMode,
                    backend.graph.spatialOutput.isRunning
                )
            }.value
            let outputSilenced = state.3 ? (!state.4 && state.1 == 0) : (state.0 == 0 && state.1 == 0)
            if outputSilenced && state.2 {
                enteredWarmStandby = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(enteredWarmStandby, "Concurrent prepareNext during pause micro-fade must not abort standby pause")

        // Standby timer (3.0s) must stop AVAudioEngine and restore output/master volume to 1.
        var exitedStandby = false
        for _ in 0..<180 {
            let state = await Task { @PlaybackAudioActor in
                (backend.graph.engine.isRunning, backend.graph.masterVolume, backend.graph.outputVolume)
            }.value
            if !state.0 && state.1 == 1 && state.2 == 1 {
                exitedStandby = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(exitedStandby, "Warm standby must pause AVAudioEngine after timeout and restore volume")

        // Resuming playback must fade back to full volume cleanly.
        engine.play()
        var resumedFullVolume = false
        for _ in 0..<100 {
            let ok = await Task { @PlaybackAudioActor in
                backend.player.rate > 0 && backend.graph.outputVolume >= 0.99 && backend.graph.masterVolume >= 0.99
            }.value
            if ok { resumedFullVolume = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(resumedFullVolume)
    }

    func testSeekDuringPauseMicroFadeStillSchedulesStandbyEngineShutdown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 8)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: songA, nextURL: songB, autoplay: true)
        for _ in 0..<150 {
            if engine.isPlaybackConfirmed {
                let backendReady = await Task { @PlaybackAudioActor in
                    backend.graph.masterVolume >= 0.99 && backend.incoming.isReadyForHandoff()
                }.value
                if backendReady { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Pause and immediately seek within the 34ms micro-fade window.
        engine.pause()
        try await Task.sleep(for: .milliseconds(6))
        engine.seek(to: 2.0)
        _ = await engine.debugBackendState()

        let afterSeekRate = await Task { @PlaybackAudioActor in backend.player.rate }.value
        XCTAssertEqual(afterSeekRate, 0)

        // Direct backend advancePrepared(shouldContinuePlaying: true) while masterVolume == 0 in warm standby must fade back to 1.
        let advanced = await Task { @PlaybackAudioActor in
            backend.advancePrepared(expectedGeneration: 1, nextGeneration: 2, shouldContinuePlaying: true, sequence: 99)
        }.value
        XCTAssertTrue(advanced)
        var fadedIn = false
        for _ in 0..<80 {
            let vol = await Task { @PlaybackAudioActor in backend.graph.masterVolume }.value
            if vol >= 0.99 { fadedIn = true; break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(fadedIn, "advancePrepared(shouldContinuePlaying: true) from warm standby must ramp masterVolume back to 1")

        // Now verify pause + immediate seek exits warm standby cleanly after 3s timeout.
        await Task { @PlaybackAudioActor in
            backend.pause(generation: 2, sequence: 100)
        }.value
        try await Task.sleep(for: .milliseconds(6))
        await Task { @PlaybackAudioActor in
            backend.seek(to: 1.0, generation: 2, sequence: 101)
        }.value

        var enginePausedAfterSeek = false
        for _ in 0..<180 {
            let state = await Task { @PlaybackAudioActor in
                (backend.graph.engine.isRunning, backend.graph.masterVolume)
            }.value
            if !state.0 && state.1 == 1 {
                enginePausedAfterSeek = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(enginePausedAfterSeek, "flushPendingPauseIfNeeded during seek must schedule standby engine pause")
    }

    func testPauseDuringAutoMixDefersEffectResetUntilMicroFadeReachesSilence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 6)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 6)

        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .fallback,
                outgoingStartTime: 0.85,
                incomingStartTime: 0,
                duration: 2.5,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true

        let resA = PlaybackResource(url: songA, songID: "local:a", entryID: UUID())
        let resB = PlaybackResource(url: songB, songID: "local:b", entryID: UUID())
        engine.load(resource: resA, next: resB, position: 0, autoplay: true)

        var enteredAutoMix = false
        for _ in 0..<200 {
            let active = await Task { @PlaybackAudioActor in
                backend.isCrossfading && backend.mixStartHostTime != nil && backend.graph.masterVolume >= 0.99
            }.value
            if active { enteredAutoMix = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(enteredAutoMix, "Expected AutoMix crossfade to become active")

        engine.pause()
        try await Task.sleep(for: .milliseconds(5))
        let midFade = await Task { @PlaybackAudioActor in
            (backend.graph.outputVolume, backend.mixStartHostTime != nil)
        }.value
        if midFade.0 > 0 {
            XCTAssertTrue(midFade.1, "AutoMix must not reset outgoing deck back to 100% while outputVolume is still audible")
        }

        var settled = false
        for _ in 0..<60 {
            let state = await Task { @PlaybackAudioActor in
                (
                    backend.player.rate,
                    backend.incoming.rate,
                    backend.mixStartHostTime == nil,
                    backend.graph.engine.isInManualRenderingMode,
                    backend.graph.spatialOutput.isRunning,
                    backend.graph.masterVolume
                )
            }.value
            let outputStopped = state.3 ? !state.4 : state.5 == 0
            if state.0 == 0 && state.1 == 0 && state.2 && outputStopped {
                settled = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(settled, "AutoMix must tear down cleanly once pause micro-fade reaches silence")
    }
}
