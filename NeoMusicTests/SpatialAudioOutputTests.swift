import AVFoundation
import Synchronization
import XCTest
@testable import NeoMusic

@MainActor
final class SpatialAudioOutputTests: XCTestCase {
    private func makeToneWAV(
        in dir: URL,
        name: String,
        seconds: Double,
        channels: UInt16 = 2,
        sampleRate: UInt32 = 48_000,
        frequency: Double = 440,
        amplitude: Double = 0.4
    ) throws -> URL {
        let url = dir.appendingPathComponent(name)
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
            let phase = 2.0 * Double.pi * frequency * Double(frame) / Double(sampleRate)
            let value = Int16(max(-32767, min(32767, (sin(phase) * amplitude * 32767.0).rounded())))
            for channel in 0..<Int(channels) {
                samples[frame * Int(channels) + channel] = value.littleEndian
            }
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
        return url
    }

    private func makeTempDir() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent("SpatialAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testEngineReadinessDoesNotPrimeOutput() async throws {
        let ready = try await Task { @PlaybackAudioActor in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            try graph.ensureEngineRunning()
            return graph.engine.isRunning && !graph.spatialOutput.isRunning
                && graph.engine.manualRenderingSampleTime == 0 && graph.bufferedLeadSeconds == 0
        }.value
        XCTAssertTrue(ready)
    }

    func testAutomaticFlushReplaysQueuedFramesBeforePullingNewAudio() throws {
        let rendered = Mutex<Int64>(0)
        let output = SpatialAudioOutputRenderer(sampleRate: 48_000, maximumFramesPerSlice: 512) { count, _, sample in
            rendered.withLock { frames in
                sample?.pointee = frames
                frames += Int64(count)
            }
            return count
        }
        defer { output.stop() }
        try output.start()
        let renderer = try XCTUnwrap(output.value(forKey: "renderer") as? AVSampleBufferAudioRenderer)
        let before = rendered.withLock { $0 }
        XCTAssertGreaterThan(before, 12_000)
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer)
        _ = output.allowedAudioSpatializationFormats // Synchronize with the pump queue.
        XCTAssertLessThan(rendered.withLock { $0 } - before, 6_000)
        XCTAssertGreaterThan(output.bufferedLeadSeconds, 0.2)
    }

    func testSlowSeekRequiresFutureStartAndRejectsMissedRetry() throws {
        let first = try XCTUnwrap(SingAlongHandoff.nextSeek(
            live: 24.5487, ready: 23.8873, attempts: 0, previousDuration: 0, duration: 120
        ))
        XCTAssertEqual(first, 24.5487)
        let retry = try XCTUnwrap(SingAlongHandoff.nextSeek(
            live: 24.826, ready: first, attempts: 1, previousDuration: 0.271, duration: 120
        ))
        let liveAfterSeek = 24.826 + 0.331
        XCTAssertGreaterThan(retry, liveAfterSeek)
        XCTAssertNil(try SingAlongHandoff.nextSeek(
            live: liveAfterSeek, ready: retry, attempts: 2, previousDuration: 0.331, duration: 120
        ))
        XCTAssertThrowsError(try SingAlongHandoff.nextSeek(
            live: retry + 0.28, ready: retry, attempts: 2, previousDuration: 0.8, duration: 120
        ))
    }

    func testTimelineDoesNotAdvanceBeforeAudibleStartSeekOrResume() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for channels: UInt16 in [2, 4] {
            let url = try makeToneWAV(in: dir, name: "prime-\(channels).wav", seconds: 8, channels: channels)
            try await Task { @PlaybackAudioActor in
                let backend = PlaybackAudioBackend()
                let snapshots = Mutex<[PlaybackBackendSnapshot]>([])
                backend.bootstrap(onSnapshot: { snapshot in
                    snapshots.withLock { $0.append(snapshot) }
                }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
                defer { backend.shutdown() }
                let mix: PlaybackChannelMix = channels == 4 ? .fourChannelSingAlong(initialVocalLevel: 0.4) : .standard
                backend.load(resource: PlaybackResource(url: url, channelMix: mix), next: nil,
                             position: 0, generation: 1, sequence: 1)
                backend.play(generation: 1, sequence: 2)
                for sequence: UInt64 in [2, 3, 5] {
                    var start = 0.0
                    if sequence == 3 {
                        start = 3
                        backend.seek(to: start, generation: 1, sequence: 3)
                    } else if sequence == 5 {
                        let before = try XCTUnwrap(backend.player.currentPlaybackTime)
                        backend.pause(generation: 1, sequence: 4)
                        for _ in 0..<100 where backend.graph.spatialOutput.isRunning {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        start = try XCTUnwrap(backend.player.currentPlaybackTime)
                        XCTAssertEqual(start, before, accuracy: 0.05)
                        backend.play(generation: 1, sequence: 5)
                    }
                    try await backend.player.waitUntilReady()
                    if sequence != 5 {
                        let first = try XCTUnwrap(backend.player.currentPlaybackTime)
                        XCTAssertEqual(first, start, accuracy: 0.06)
                        let rate = backend.effectivePlaybackRate(at: start)
                        let anchor = PlaybackTimelineAnchor(baseElapsed: start, hostTimestamp: 10, rate: rate, duration: 8)
                        XCTAssertEqual(anchor.elapsed(at: 10.55), start)
                    }
                    for _ in 0..<150 {
                        if let last = snapshots.withLock({ $0.last }),
                           last.playbackRate > 0 {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let samples = snapshots.withLock { $0.filter { $0.sequence == sequence } }
                    XCTAssertGreaterThan(samples.last?.playbackRate ?? 0, 0)
                    if sequence == 5 {
                        // Hot pause resumes immediately at rate 1 with no priming stall; verify real audio advances.
                        try await Task.sleep(for: .milliseconds(150))
                        XCTAssertGreaterThan(try XCTUnwrap(backend.player.currentPlaybackTime), start + 0.05)
                    } else {
                        XCTAssertFalse(samples.contains { ($0.elapsed ?? start) <= start && $0.playbackRate > 0 })
                        XCTAssertGreaterThan(samples.last?.elapsed ?? 0, start)
                    }
                }
            }.value
        }
    }

    func testPauseClearsLeadAndResumesAtAudiblePosition() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for channels: UInt16 in [2, 4] {
            let url = try makeToneWAV(in: dir, name: "pause-\(channels).wav", seconds: 5, channels: channels)
            let state = try await Task { @PlaybackAudioActor in
                let backend = PlaybackAudioBackend()
                backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
                defer { backend.shutdown() }
                let mix: PlaybackChannelMix = channels == 4 ? .fourChannelSingAlong(initialVocalLevel: 0.4) : .standard
                backend.load(resource: PlaybackResource(url: url, channelMix: mix), next: nil,
                             position: 1, generation: 1, sequence: 1)
                try await backend.player.waitUntilReady()
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                let lead = backend.graph.bufferedLeadSeconds
                let heard = backend.player.currentPlaybackTime ?? -1
                backend.pause(generation: 1, sequence: 3)
                for _ in 0..<100 where backend.graph.spatialOutput.isRunning {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let frozen = backend.player.currentPlaybackTime ?? -2
                let holding = backend.graph.engine.isRunning && backend.graph.spatialOutput.isHoldingPausedBuffer
                backend.play(generation: 1, sequence: 4)
                try await backend.player.waitUntilReady()
                let resumed = backend.player.currentPlaybackTime ?? -3
                return (lead, heard, frozen, holding, resumed)
            }.value
            XCTAssertGreaterThan(state.0, 0.2)
            XCTAssertEqual(state.1, state.2, accuracy: 0.15)
            XCTAssertTrue(state.3)
            XCTAssertEqual(state.2, state.4, accuracy: 0.15)
        }
    }

    func testEngineOperatesInManualRenderingModeWithoutDirectDeviceOutput() async throws {
        let graph = SharedAudioGraph()
        let initial = await Task { @PlaybackAudioActor () -> (Bool, Double, AVAudioChannelCount, Bool) in
            let engine = graph.engine
            return (
                engine.isInManualRenderingMode,
                engine.manualRenderingFormat.sampleRate,
                engine.manualRenderingFormat.channelCount,
                engine.isRunning
            )
        }.value

        XCTAssertTrue(initial.0, "AVAudioEngine must run in manual rendering mode to bypass RemoteIO")
        XCTAssertEqual(initial.1, 48_000, accuracy: 0.1)
        XCTAssertEqual(initial.2, 2)
        XCTAssertFalse(initial.3)

        let started = try await Task { @PlaybackAudioActor () -> Bool in
            try graph.startIfNeeded()
            return graph.engine.isRunning && graph.spatialOutput.isRunning
        }.value
        XCTAssertTrue(started)

        let paused = await Task { @PlaybackAudioActor () -> Bool in
            graph.pause()
            return !graph.engine.isRunning && !graph.spatialOutput.isRunning
        }.value
        XCTAssertTrue(paused)

        let restarted = try await Task { @PlaybackAudioActor () -> Bool in
            try graph.startIfNeeded()
            return graph.engine.isRunning
        }.value
        XCTAssertTrue(restarted)

        let stopped = await Task { @PlaybackAudioActor () -> Bool in
            graph.stop()
            return !graph.engine.isRunning && graph.engine.isInManualRenderingMode
        }.value
        XCTAssertTrue(stopped)
    }

    func testSpatialRendererConfiguresStereoSpatializationAndLowLatencyLeadCap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let toneURL = try makeToneWAV(in: dir, name: "tone_1k.wav", seconds: 3.0, frequency: 440, amplitude: 0.6)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        let subscription = backend.graph.analyzer.subscribe()
        defer { withExtendedLifetime(subscription) {} }

        let config = await Task { @PlaybackAudioActor () -> (AVAudioSpatializationFormats, Bool) in
            (
                backend.graph.spatialOutput.allowedAudioSpatializationFormats,
                backend.graph.spatialOutput.delaysRateChangeUntilHasSufficientMediaData
            )
        }.value
        XCTAssertEqual(config.0, .monoStereoAndMultichannel)
        XCTAssertFalse(config.1, "delaysRateChangeUntilHasSufficientMediaData must be false to prevent low-latency pump deadlock")

        engine.load(url: toneURL, autoplay: true)

        var maxLead: Double = 0
        var sawNonZeroSpectrum = false
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(45))
            let sample = await Task { @PlaybackAudioActor () -> (Double, [Float], Float) in
                (
                    backend.graph.bufferedLeadSeconds,
                    backend.graph.spectrumLevels(),
                    backend.player.rate
                )
            }.value
            maxLead = max(maxLead, sample.0)
            if sample.1.contains(where: { $0 > 0.01 }) {
                sawNonZeroSpectrum = true
            }
        }

        // 0.55s lead prevents AirPods Spatial Audio starvation on physical hardware while staying bounded.
        XCTAssertLessThanOrEqual(maxLead, 0.62, "Buffered lead must remain bounded near 0.55s (observed \(maxLead)s)")
        XCTAssertTrue(sawNonZeroSpectrum, "AudioSpectrumAnalyzer must continue receiving non-zero samples from offline rendering")
    }

    func testSingAlongAndAutoMixRemainFunctionalThroughSpatialPipeline() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origURL = try makeToneWAV(in: dir, name: "orig.wav", seconds: 4.0, channels: 2)
        let accURL = try makeToneWAV(in: dir, name: "acc.wav", seconds: 4.0, channels: 4)

        // Part 1: 4-channel sing-along playback, live vocal adjustment, and continuous 0.18s crossfade.
        let singBackend = PlaybackAudioBackend()
        let recordedSnapshots = Mutex<[PlaybackBackendSnapshot]>([])
        let singResult = try await Task { @PlaybackAudioActor () -> (Double, Double, Float, Float, Bool) in
            singBackend.bootstrap(
                onSnapshot: { snapshot in
                    recordedSnapshots.withLock { $0.append(snapshot) }
                },
                onAdvanced: { _, _, _ in },
                onFinished: { _, _ in }
            )
            defer { singBackend.stop(generation: 99, sequence: 99) }

            let original = PlaybackResource(url: origURL, quality: "lossless", songID: "spatial-sing")
            singBackend.load(resource: original, next: nil, position: 0, generation: 1, sequence: 1)
            singBackend.play(generation: 1, sequence: 2)
            try await singBackend.player.waitUntilReady()
            for _ in 0..<150 {
                if singBackend.effectivePlaybackRate(at: singBackend.player.currentPlaybackTime) > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(singBackend.effectivePlaybackRate(at: singBackend.player.currentPlaybackTime), 0)

            recordedSnapshots.withLock { $0.removeAll() }
            let acc = PlaybackResource(
                url: accURL,
                quality: "exhigh",
                songID: "spatial-sing",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.5)
            )
            let preOnElapsed = try XCTUnwrap(singBackend.player.currentPlaybackTime)
            let preOnTime = ProcessInfo.processInfo.systemUptime
            let onSnap = try await singBackend.replaceResource(
                resource: acc,
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 3,
                fallbackElapsed: 0.08,
                fadesTransition: true,
                onSwapped: { _ in true }
            )
            XCTAssertEqual(
                try XCTUnwrap(onSnap.elapsed) - preOnElapsed,
                onSnap.hostTimestamp - preOnTime, accuracy: 0.06
            )
            singBackend.setSingAlongVocalLevel(0.2)
            try await Task.sleep(for: .milliseconds(40))

            let preOffElapsed = try XCTUnwrap(singBackend.player.currentPlaybackTime)
            let preOffTime = ProcessInfo.processInfo.systemUptime
            let offSnap = try await singBackend.replaceResource(
                resource: original,
                expectedGeneration: 2,
                nextGeneration: 3,
                sequence: 4,
                fallbackElapsed: 0.3,
                fadesTransition: true,
                onSwapped: { _ in true }
            )
            XCTAssertEqual(
                try XCTUnwrap(offSnap.elapsed) - preOffElapsed,
                offSnap.hostTimestamp - preOffTime, accuracy: 0.06
            )
            return (
                onSnap.playbackRate,
                offSnap.playbackRate,
                singBackend.player.volume,
                singBackend.graph.masterVolume,
                singBackend.graph.engine.isRunning
            )
        }.value

        let snapshots = recordedSnapshots.withLock { $0 }
        XCTAssertFalse(snapshots.contains { $0.playbackRate == 0 }, "Sing-along crossfade must remain continuous")
        XCTAssertGreaterThan(singResult.0, 0)
        XCTAssertGreaterThan(singResult.1, 0)
        XCTAssertEqual(singResult.2, 1.0, accuracy: 0.001)
        XCTAssertEqual(singResult.3, 1.0, accuracy: 0.001)
        XCTAssertTrue(singResult.4)

        // Part 2: AutoMix exactEndHostTime, mixStartHostTime, and automatic track advance.
        let songA = try makeToneWAV(in: dir, name: "mix_a.wav", seconds: 4.0, channels: 2)
        let songB = try makeToneWAV(in: dir, name: "mix_b.wav", seconds: 4.0, channels: 2)

        let advanceCount = Mutex(0)
        let mixBackend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .fallback,
                outgoingStartTime: 0.45,
                incomingStartTime: 0,
                duration: 0.6,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1
            )
        }
        let mixEngine = LocalPlaybackEngine(backend: mixBackend, activateSession: { true })
        defer { mixEngine.shutdown() }
        mixEngine.onAdvanced = { _ in
            advanceCount.withLock { $0 += 1 }
        }
        mixEngine.autoMixEnabled = true

        let resA = PlaybackResource(url: songA, songID: "local:a", entryID: UUID())
        let resB = PlaybackResource(url: songB, songID: "local:b", entryID: UUID())
        mixEngine.load(resource: resA, next: resB, position: 0, autoplay: true)

        var sawExactEnd = false
        var sawMixStart = false
        for _ in 0..<220 {
            let state = await Task { @PlaybackAudioActor () -> (Bool, Bool) in
                (mixBackend.player.exactEndHostTime() != nil, mixBackend.mixStartHostTime != nil)
            }.value
            if state.0 { sawExactEnd = true }
            if state.1 { sawMixStart = true }
            if advanceCount.withLock({ $0 }) >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(sawExactEnd, "exactEndHostTime() must resolve under manual rendering mode")
        XCTAssertTrue(sawMixStart, "AutoMix mixStartHostTime must schedule under manual rendering mode")
        XCTAssertEqual(advanceCount.withLock { $0 }, 1, "AutoMix must advance exactly once")
    }

    func testSeekFlushesQueuedOutputAndNaturalEndDrainsTail() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let longSong = try makeToneWAV(in: dir, name: "seek_song.wav", seconds: 6.0, channels: 2)
        let shortSong = try makeToneWAV(in: dir, name: "short_song.wav", seconds: 0.35, channels: 2)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: longSong, autoplay: true)
        for _ in 0..<100 {
            if engine.isPlaybackConfirmed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(120))

        engine.seek(to: 3.5)
        _ = await engine.debugBackendState()
        let postSeek = await Task { @PlaybackAudioActor () -> Double? in
            backend.player.currentPlaybackTime
        }.value
        XCTAssertNotNil(postSeek)
        XCTAssertGreaterThanOrEqual(postSeek ?? 0, 3.45, "Seek must jump immediately without reverting to flushed pre-seek position")

        var finishedCount = 0
        engine.onFinished = {
            finishedCount += 1
        }
        engine.load(url: shortSong, autoplay: true)

        for _ in 0..<150 {
            if finishedCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(finishedCount, 1, "Short audio natural completion must drain tail and trigger onFinished")
    }

    func testAdvancePreparedFlushesQueuedOutput() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "adv_a.wav", seconds: 4.0, channels: 2)
        let songB = try makeToneWAV(in: dir, name: "adv_b.wav", seconds: 4.0, channels: 2)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(resource: PlaybackResource(url: songA, songID: "a"), next: PlaybackResource(url: songB, songID: "b"), position: 0, autoplay: true)
        for _ in 0..<100 {
            if engine.isPlaybackConfirmed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(120))

        let beforeLead = await Task { @PlaybackAudioActor () -> Double in
            backend.graph.bufferedLeadSeconds
        }.value
        XCTAssertGreaterThan(beforeLead, 0.2)

        // Manual advancePrepared directly on the backend with shouldContinuePlaying=false must stop/flush the outgoing renderer queue.
        let flushed = await Task { @PlaybackAudioActor () -> (Bool, Double, Bool) in
            let ok = backend.advancePrepared(expectedGeneration: 1, nextGeneration: 2, shouldContinuePlaying: false, sequence: 50)
            return (ok, backend.graph.bufferedLeadSeconds, backend.graph.spatialOutput.isRunning)
        }.value
        XCTAssertTrue(flushed.0)
        XCTAssertEqual(flushed.1, 0, accuracy: 0.0001, "advancePrepared must flush stale outgoing spatial buffer")
        XCTAssertFalse(flushed.2)
    }

    func testReplaceResourceAppliesRacedSeekDuringSwapCallback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "race_a.wav", seconds: 6.0, channels: 2)
        let songB = try makeToneWAV(in: dir, name: "race_b.wav", seconds: 6.0, channels: 2)

        let backend = PlaybackAudioBackend()
        await Task { @PlaybackAudioActor in
            backend.bootstrap(
                onSnapshot: { _ in },
                onAdvanced: { _, _, _ in },
                onFinished: { _, _ in }
            )
            backend.load(resource: PlaybackResource(url: songA, songID: "a"), next: nil, position: 0.5, generation: 1, sequence: 1)
            try? await backend.player.waitUntilReady()
            backend.play(generation: 1, sequence: 2)
            try? await backend.player.waitUntilReady()
        }.value
        defer {
            Task { @PlaybackAudioActor in backend.shutdown() }
        }

        let finalSnapshot = try await Task { @PlaybackAudioActor in
            try await backend.replaceResource(
                resource: PlaybackResource(url: songB, songID: "b"),
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 10,
                fallbackElapsed: 0.5,
                fadesTransition: false,
                onSwapped: { _ in
                    // Simulate a seek arriving from @MainActor under the pre-swap generation (1)
                    // while onSwapped is in flight after PlaybackAudioBackend switched to generation (2).
                    let done = DispatchSemaphore(value: 0)
                    Task { @PlaybackAudioActor in
                        backend.seek(to: 3.25, generation: 1, sequence: 11)
                        done.signal()
                    }
                    _ = done.wait(timeout: .now() + 2)
                    return true
                }
            )
        }.value

        XCTAssertEqual(finalSnapshot.sequence, 11, "Raced seek during onSwapped must advance snapshot sequence instead of being dropped")
        let elapsed = finalSnapshot.elapsed ?? 0
        XCTAssertGreaterThanOrEqual(elapsed, 3.2, "Raced seek during onSwapped must reposition the newly swapped deck")
    }

    func testConfigurationChangeRecoveryKeepsLocalPlaybackTimeContinuous() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = try makeToneWAV(in: dir, name: "route_switch.wav", seconds: 8.0, channels: 2)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: song, position: 1.5, autoplay: true)
        for _ in 0..<100 {
            if engine.isPlaybackConfirmed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(250))

        let check = await Task { @PlaybackAudioActor () -> (Double, Double, Double, Double) in
            let lead = backend.graph.bufferedLeadSeconds
            let before = backend.player.currentPlaybackTime ?? -1
            let engineBefore = backend.player.enginePlaybackTime ?? -1
            backend.player.recoverAfterConfigurationChange()
            let after = backend.player.currentPlaybackTime ?? -1
            return (lead, before, engineBefore, after)
        }.value

        XCTAssertGreaterThan(check.0, 0.2, "Expected active buffered lead during playback")
        XCTAssertGreaterThan(check.2, check.1 + 0.15, "Engine render head should lead audible time by bufferedLeadSeconds")
        XCTAssertEqual(check.3, check.1, accuracy: 0.08, "Route/configuration recovery must not rewind or jump forward by bufferedLeadSeconds")
    }

    func testClockCatchUpResumesWithoutFiveSecondFreeze() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = try makeToneWAV(in: dir, name: "catchup_resume.wav", seconds: 15.0, channels: 2)

        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: song, position: 7.72, autoplay: true)
        for _ in 0..<100 {
            if engine.isPlaybackConfirmed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.isPlaybackConfirmed)

        // Establish a steady forward clock around 7.72s.
        let baseNow = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: 7.728, duration: 15.0, playbackRate: 1.0,
            isStreamingNetwork: false, canPreloadNetwork: false,
            failedNextURL: nil, error: nil, hostTimestamp: baseNow
        ))
        XCTAssertEqual(engine.timelineAnchor.rate, 1.0)

        // Simulate Bluetooth route-switch dip: audio pauses at 7.469s while display is at 7.728s.
        let dipTime = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: 7.469, duration: 15.0, playbackRate: 0.0,
            isStreamingNetwork: false, canPreloadNetwork: false,
            failedNextURL: nil, error: nil, hostTimestamp: dipTime
        ))
        let held = engine.timelineAnchor.baseElapsed
        XCTAssertEqual(engine.timelineAnchor.rate, 0.0, "Display clock must hold steady instead of snapping backward")
        XCTAssertGreaterThanOrEqual(held, 7.728)

        // Simulate spatial.recover.cleared: audio resumes at 7.491s (still ~240ms behind held display).
        // No further backend snapshot will arrive for 5s, so LocalPlaybackEngine must resume on its own.
        let resumeTime = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: 7.491, duration: 15.0, playbackRate: 1.0,
            isStreamingNetwork: false, canPreloadNetwork: false,
            failedNextURL: nil, error: nil, hostTimestamp: resumeTime
        ))
        XCTAssertEqual(engine.timelineAnchor.rate, 0.0, "Clock should keep holding while audio catches up")
        XCTAssertEqual(engine.timelineAnchor.baseElapsed, held, accuracy: 0.001)

        // At 100ms audio is still ~140ms behind held, so the clock must stay paused on held.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(engine.timelineAnchor.rate, 0.0, "Clock should still hold before audio reaches held position")

        // After catch-up (~240ms total, well under the 5s backend heartbeat), clock must resume forward from held.
        var resumed = false
        for _ in 0..<25 {
            if engine.timelineAnchor.rate > 0 {
                resumed = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(resumed, "Lyric clock must resume automatically after catch-up without waiting for the 5s heartbeat")
        XCTAssertGreaterThanOrEqual(engine.elapsed, held, "Resumed lyric clock must continue forward without snapping backward")
    }
}
