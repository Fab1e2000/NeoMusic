import AVFoundation
import Synchronization
import XCTest
@testable import NeoMusic

private final class RenderedFrameCounter: Sendable {
    private let frames = Mutex<Int64>(0)

    func advance(by count: Int64) -> Int64 {
        frames.withLock { value in
            let current = value
            value += count
            return current
        }
    }

    var total: Int64 {
        frames.withLock { $0 }
    }
}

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

    nonisolated private static func makeCountingOutput() -> (output: SpatialAudioOutputRenderer, counter: RenderedFrameCounter) {
        let counter = RenderedFrameCounter()
        let output = SpatialAudioOutputRenderer(sampleRate: 48_000, maximumFramesPerSlice: 512) { count, _, sample in
            sample?.pointee = counter.advance(by: Int64(count))
            return count
        }
        return (output, counter)
    }

    func testAutomaticFlushReplaysQueuedFramesBeforePullingNewAudio() throws {
        let (output, counter) = Self.makeCountingOutput()
        defer { output.stop() }
        try output.start()
        let renderer = try XCTUnwrap(output.value(forKey: "renderer") as? AVSampleBufferAudioRenderer)
        let before = counter.total
        XCTAssertGreaterThan(before, 12_000)
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: renderer)
        _ = output.allowedAudioSpatializationFormats // Synchronize with the pump queue.
        XCTAssertLessThan(counter.total - before, 6_000)
        XCTAssertGreaterThan(output.bufferedLeadSeconds, 0.2)
    }

    func testSlowSeekRequiresFutureStartAndRejectsMissedRetry() throws {
        let first = try XCTUnwrap(SingAlongHandoff.nextSeek(
            live: 24.5487, ready: 23.8873, attempts: 0, previousDuration: 0, duration: 120
        ))
        XCTAssertEqual(first, 24.5487 + SingAlongHandoff.localLookahead, accuracy: 0.0001)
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
                outgoingStartTime: 1.0,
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
                    let done = RenderedFrameCounter()
                    Task(priority: .userInteractive) { @PlaybackAudioActor in
                        backend.seek(to: 3.25, generation: 1, sequence: 11)
                        _ = done.advance(by: 1)
                    }
                    let deadline = Date().addingTimeInterval(2)
                    while done.total == 0, Date() < deadline {
                        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.002))
                    }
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

        // Establish a steady forward clock slightly ahead of live elapsed so setup never triggers catch-up.
        let anchorBase = max(engine.elapsed + 0.15, 8.0)
        let baseNow = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: anchorBase, duration: 15.0, playbackRate: 1.0,
            isStreamingNetwork: false, canPreloadNetwork: false,
            failedNextURL: nil, error: nil, hostTimestamp: baseNow
        ))
        XCTAssertEqual(engine.timelineAnchor.rate, 1.0)

        // Simulate Bluetooth route-switch dip: audio pauses ~260ms behind display.
        let dipTime = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: anchorBase - 0.26, duration: 15.0, playbackRate: 0.0,
            isStreamingNetwork: false, canPreloadNetwork: false,
            failedNextURL: nil, error: nil, hostTimestamp: dipTime
        ))
        let held = engine.timelineAnchor.baseElapsed
        XCTAssertEqual(engine.timelineAnchor.rate, 0.0, "Display clock must hold steady instead of snapping backward")
        XCTAssertGreaterThanOrEqual(held, anchorBase)

        // Simulate spatial.recover.cleared: audio resumes ~240ms behind held display.
        // No further backend snapshot will arrive for 5s, so LocalPlaybackEngine must resume on its own.
        let resumeTime = ProcessInfo.processInfo.systemUptime
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: 1, sequence: 99, isLoading: false, isCrossfading: false,
            elapsed: held - 0.24, duration: 15.0, playbackRate: 1.0,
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
        for _ in 0..<30 {
            if engine.timelineAnchor.rate > 0 {
                resumed = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(resumed, "Lyric clock must resume automatically after catch-up without waiting for the 5s heartbeat")
        XCTAssertGreaterThanOrEqual(engine.elapsed, held, "Resumed lyric clock must continue forward without snapping backward")
    }

    func testSeekDuringHotPauseDoesNotResumeAudioPlayback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = try makeToneWAV(in: dir, name: "hot_pause_seek.wav", seconds: 8.0, channels: 2)

        let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Float, Bool, Double, Double) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.load(resource: PlaybackResource(url: song, songID: "hot-pause"), next: nil,
                         position: 0.5, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            for _ in 0..<100 where !backend.graph.spatialOutput.isRunning {
                try await Task.sleep(for: .milliseconds(10))
            }

            backend.pause(generation: 1, sequence: 3)
            for _ in 0..<100 where !backend.graph.spatialOutput.isHoldingPausedBuffer {
                try await Task.sleep(for: .milliseconds(5))
            }
            let wasHolding = backend.graph.spatialOutput.isHoldingPausedBuffer

            backend.seek(to: 4.0, generation: 1, sequence: 4)
            try await Task.sleep(for: .milliseconds(150))

            return (
                wasHolding,
                backend.isPlaying,
                backend.player.rate,
                backend.graph.spatialOutput.isRunning,
                backend.graph.bufferedLeadSeconds,
                backend.player.currentPlaybackTime ?? -1
            )
        }.value

        XCTAssertTrue(result.0, "Expected backend to enter hot pause before seek")
        XCTAssertFalse(result.1, "Backend must remain paused after seek during hot pause")
        XCTAssertEqual(result.2, 0, "Deck rate must remain 0 after seek during hot pause")
        XCTAssertFalse(result.3, "Spatial output must not restart while paused")
        XCTAssertEqual(result.4, 0, accuracy: 0.001, "No audio should be queued while paused")
        XCTAssertEqual(result.5, 4.0, accuracy: 0.1, "Paused position should stay at the seek target")
    }

    func testRouteSwitchHoldResyncsWithoutFiveSecondFreeze() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = try makeToneWAV(in: dir, name: "route_resync.wav", seconds: 12.0, channels: 2)

        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: song, position: 1.0, autoplay: true)
        for _ in 0..<100 where !engine.isPlaybackConfirmed {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.isPlaybackConfirmed)
        XCTAssertGreaterThan(engine.timelineAnchor.rate, 0)

        engine.holdClockForRouteSwitchForTesting(resyncDelay: .milliseconds(80))
        let held = engine.timelineAnchor.baseElapsed
        XCTAssertEqual(engine.timelineAnchor.rate, 0, "Route switch hold should immediately freeze extrapolation")

        var resumed = false
        for _ in 0..<30 {
            if engine.timelineAnchor.rate > 0 {
                resumed = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(resumed, "Route switch hold must resync promptly without waiting for the 5s backend heartbeat")
        XCTAssertGreaterThanOrEqual(engine.elapsed, held - 0.01)
    }

    func testResumeHoldingBufferRefreshesHostTimeAnchorImmediately() async throws {
        let (output, counter) = Self.makeCountingOutput()
        defer { output.stop() }

        try output.start()
        let beforePause = counter.total
        XCTAssertGreaterThan(beforePause, 12_000)
        XCTAssertTrue(output.pauseHoldingBuffer())

        try await Task.sleep(for: .milliseconds(220))
        let nowBeforeResume = mach_absolute_time()
        XCTAssertTrue(output.resumeHoldingBuffer())

        let engineEnd = AVAudioFramePosition(counter.total)
        let anchorHost = output.audibleHostTime(forEngineSampleTime: engineEnd)
        XCTAssertGreaterThanOrEqual(anchorHost, nowBeforeResume, "Resuming from hot pause must immediately refresh host-time anchor")
    }

    func testAutoMixArmsUsingEnginePlaybackTimeBeforeLateMonitorWindow() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "automix_engine_a.wav", seconds: 10.0, channels: 2)
        let songB = try makeToneWAV(in: dir, name: "automix_engine_b.wav", seconds: 6.0, channels: 2)

        // outgoingStartTime=1.6s on a 10s track leaves 8.4s remaining (> 4.5s legacy fastWindow),
        // exercising both enginePlaybackTime arming and AutoMix high-frequency polling.
        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .fallback,
                outgoingStartTime: 1.6,
                incomingStartTime: 0,
                duration: 0.8,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true

        var advanced = 0
        engine.onAdvanced = { _ in advanced += 1 }
        engine.load(
            resource: PlaybackResource(url: songA, songID: "local:long-a", entryID: UUID()),
            next: PlaybackResource(url: songB, songID: "local:long-b", entryID: UUID()),
            position: 0,
            autoplay: true
        )

        var sawMixStart = false
        var missedEntryPoint = false
        for _ in 0..<250 {
            let state = await Task { @PlaybackAudioActor () -> (Bool, String?) in
                (backend.mixStartHostTime != nil, backend.autoMixStatus)
            }.value
            if state.0 { sawMixStart = true }
            if state.1?.contains("已错过切入点") == true { missedEntryPoint = true }
            if advanced >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertFalse(missedEntryPoint, "AutoMix must not falsely miss outgoingStartTime due to 0.55s lead + 250ms polling")
        XCTAssertTrue(sawMixStart, "AutoMix must arm using enginePlaybackTime")
        XCTAssertEqual(advanced, 1)
    }

    func testExitingSingAlongTo44100LocalFileAfterEnginePreRunCrossfadesWithoutPreFadeDrift() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let intro48 = try makeToneWAV(in: dir, name: "intro_48k.wav", seconds: 6.0, channels: 2, sampleRate: 48_000)
        let orig441 = try makeToneWAV(in: dir, name: "orig_441.wav", seconds: 6.0, channels: 2, sampleRate: 44_100)
        let acc441 = try makeToneWAV(in: dir, name: "acc_441.wav", seconds: 6.0, channels: 4, sampleRate: 44_100)

        let recordedSnapshots = Mutex<[PlaybackBackendSnapshot]>([])
        let result = try await Task { @PlaybackAudioActor () -> (Int, Double, Double, Double, Bool) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { snapshot in
                recordedSnapshots.withLock { $0.append(snapshot) }
            }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            // Start on a 48kHz track and advance the offline 48kHz engine by ~1.1s (100 slices)
            // before any 44.1kHz node attaches. Without AVAudioPlayerNode clock calibration,
            // AUMultiChannelMixer's 44.1kHz bus inherits a ~94ms positive offset on
            // LocalFilePlaybackNode.engineTime and triggers pre_fade_drift (>60ms) when exiting sing-along.
            backend.load(resource: PlaybackResource(url: intro48, quality: "lossless", songID: "drift-441"),
                         next: nil, position: 0.2, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            let preFormat = backend.graph.engine.manualRenderingFormat
            let preBuf = AVAudioPCMBuffer(pcmFormat: preFormat, frameCapacity: 512)!
            try backend.graph.withEngineLock {
                for _ in 0..<100 {
                    _ = try backend.graph.engine.renderOffline(512, to: preBuf)
                }
            }

            let acc = PlaybackResource(
                url: acc441,
                quality: "exhigh",
                songID: "drift-441",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.3)
            )
            _ = try await backend.replaceResource(
                resource: acc,
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 3,
                fallbackElapsed: backend.player.currentPlaybackTime ?? 0.5,
                fadesTransition: false,
                onSwapped: { _ in true }
            )
            for _ in 0..<150 {
                if backend.effectivePlaybackRate(at: backend.player.currentPlaybackTime) > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }

            recordedSnapshots.withLock { $0.removeAll() }
            let preExitElapsed = try XCTUnwrap(backend.player.currentPlaybackTime)
            let preExitUptime = ProcessInfo.processInfo.systemUptime
            let start = ProcessInfo.processInfo.systemUptime
            let offSnap = try await backend.replaceResource(
                resource: PlaybackResource(url: orig441, quality: "lossless", songID: "drift-441"),
                expectedGeneration: 2,
                nextGeneration: 3,
                sequence: 4,
                fallbackElapsed: preExitElapsed,
                fadesTransition: true,
                onSwapped: { _ in true }
            )
            let durationMs = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let expectedElapsed = preExitElapsed + (offSnap.hostTimestamp - preExitUptime)
            return (
                durationMs,
                offSnap.elapsed ?? -1,
                expectedElapsed,
                offSnap.playbackRate,
                backend.currentResource?.isSingAlong == false
            )
        }.value

        let swapSnapshots = recordedSnapshots.withLock { $0 }
        XCTAssertFalse(swapSnapshots.contains { $0.playbackRate == 0 }, "Micro-crossfade must remain continuous without falling back to hard cut")
        XCTAssertGreaterThanOrEqual(result.0, 45, "Exiting sing-along to 44.1kHz local file must complete micro-crossfade instead of aborting on pre_fade_drift")
        XCTAssertEqual(result.1, result.2, accuracy: 0.05, "Post-swap clock must stay continuous without ~94ms jump")
        XCTAssertGreaterThan(result.3, 0)
        XCTAssertTrue(result.4)
    }

    func testHiRes96kHzLocalFileStartsImmediatelyAndReportsAccurateClockAfterPreRun() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let hiRes96 = try makeToneWAV(in: dir, name: "hires_96k.wav", seconds: 4.0, channels: 2, sampleRate: 96_000, amplitude: 0.5)

        let metrics = try await Task { @PlaybackAudioActor () -> (Double, Double, Float) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            try graph.ensureEngineRunning()
            let preFormat = graph.engine.manualRenderingFormat
            let renderBuf = AVAudioPCMBuffer(pcmFormat: preFormat, frameCapacity: 512)!
            try graph.withEngineLock {
                for _ in 0..<100 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            let file = try AVAudioFile(forReading: hiRes96)
            let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 1, initialPosition: 0.5)
            try await Task.sleep(for: .milliseconds(40))
            let startEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node.play()
            graph.stopOutput()

            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<4 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let endEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node.engineTime ?? -1
            let expected = 0.5 + Double(endEngineSample - startEngineSample) / 48_000.0
            node.stopAndClean()
            return (reported, expected, peak)
        }.value

        XCTAssertGreaterThan(metrics.2, 0.05, "96kHz Hi-Res local file must render non-zero audio immediately instead of sitting silent")
        XCTAssertEqual(metrics.0, metrics.1, accuracy: 0.015, "96kHz local clock must advance accurately without negative playerTime stall")
    }

    func testStreamingDeckPauseExplicitPositionSurvivesZeroBufferedLead() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fourChannelURL = try makeToneWAV(in: dir, name: "hot_pause_4ch.wav", seconds: 4.0, channels: 4)

        let result = try await Task { @PlaybackAudioActor () -> (Bool, Double, Double?) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.stop(generation: 99, sequence: 99) }

            let resource = PlaybackResource(
                url: fourChannelURL,
                quality: "exhigh",
                songID: "hot-pause-4ch",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.5)
            )
            backend.load(resource: resource, next: nil, position: 0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            for _ in 0..<100 where (backend.player.enginePlaybackTime ?? 0) < 0.25 {
                try await Task.sleep(for: .milliseconds(15))
            }

            // Simulate spatial renderer auto-flush during hot pause: bufferedLeadSeconds drops to 0.
            backend.graph.stopOutput()
            let leadAfterFlush = backend.graph.bufferedLeadSeconds
            let heldPosition = 0.12
            backend.player.pause(at: heldPosition)
            return (backend.player.localNode == nil, leadAfterFlush, backend.player.currentPlaybackTime)
        }.value

        XCTAssertTrue(result.0, "4-channel deck must exercise the streaming FFmpeg path (localNode == nil)")
        XCTAssertEqual(result.1, 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(result.2), 0.12, accuracy: 0.001,
                       "Explicit pause(at:) position must be preserved even after spatial output auto-flushes to 0 lead")
    }

    func testHeldOutputDoesNotExpireBufferedAudioAfterDecodeFailure() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A truncated FLAC leaves several seconds of PCM in the same drain path as a failed transfer.
        let wav = try makeToneWAV(in: dir, name: "tone.wav", seconds: 6)
        let flac = dir.appendingPathComponent("tone.flac")
        do {
            let input = try AVAudioFile(forReading: wav)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(input.length)))
            try input.read(into: buffer)
            let output = try AVAudioFile(forWriting: flac, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                AVEncoderBitDepthHintKey: 16
            ])
            try output.write(from: buffer)
        }
        let data = try Data(contentsOf: flac)
        let url = dir.appendingPathComponent("truncated.ogg")
        try data.prefix(data.count / 2).write(to: url)
        XCTAssertThrowsError(try AVAudioFile(forReading: url))

        try await Task { @PlaybackAudioActor in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.stop(generation: 99, sequence: 99) }
            backend.load(resource: PlaybackResource(url: url), next: nil, position: 0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            for _ in 0..<100 where (backend.player.enginePlaybackTime ?? 0) < 0.15 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(backend.player.localNode)
            backend.pause(generation: 1, sequence: 3)
            for _ in 0..<100 where !backend.isHoldingPausedOutput {
                try await Task.sleep(for: .milliseconds(10))
            }
            let held = try XCTUnwrap(backend.heldPausePosition)
            let seeks = backend.player.seekCount
            // Longer than the 350 ms decoder stall timeout, shorter than the 3 s standby timeout.
            try await Task.sleep(for: .milliseconds(650))
            XCTAssertTrue(backend.isHoldingPausedOutput)
            XCTAssertNil(backend.player.error)
            backend.play(generation: 1, sequence: 4)
            for _ in 0..<100 where (backend.player.currentPlaybackTime ?? 0) < held + 0.1 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(backend.player.currentPlaybackTime ?? 0, held + 0.09)
            XCTAssertEqual(backend.player.seekCount, seeks)
            for _ in 0..<500 where backend.player.error == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(backend.player.error, "The original error must still surface once PCM drains")
        }.value
    }

    func testRouteLossDuringAutoFlushedHotPausePreservesAudiblePosition() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fourChannelURL = try makeToneWAV(in: dir, name: "route_loss_hot_pause_4ch.wav", seconds: 4.0, channels: 4)

        let result = try await Task { @PlaybackAudioActor () -> (Bool, Double, Double?) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.stop(generation: 99, sequence: 99) }

            let resource = PlaybackResource(
                url: fourChannelURL,
                quality: "exhigh",
                songID: "route-loss-hot-pause",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.5)
            )
            backend.load(resource: resource, next: nil, position: 0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            for _ in 0..<100 where (backend.player.enginePlaybackTime ?? 0) < 0.35 {
                try await Task.sleep(for: .milliseconds(15))
            }

            // Enter smooth hot pause so backend records heldPausePosition while keeping player active.
            backend.pause(generation: 1, sequence: 3, immediate: false)
            for _ in 0..<100 where !backend.isHoldingPausedOutput {
                try await Task.sleep(for: .milliseconds(10))
            }
            let heldPos = try XCTUnwrap(backend.heldPausePosition)

            // Simulate spatial renderer auto-flush during hot pause (lead drops to 0), then headphone disconnect.
            backend.graph.stopOutput()
            backend.suppressPlaybackForUnavailableRoute()
            for _ in 0..<60 where backend.isHoldingPausedOutput {
                try await Task.sleep(for: .milliseconds(10))
            }
            return (backend.player.localNode == nil, heldPos, backend.player.currentPlaybackTime)
        }.value

        XCTAssertTrue(result.0)
        XCTAssertEqual(try XCTUnwrap(result.2), result.1, accuracy: 0.01,
                       "Route loss during auto-flushed hot pause must preserve the recorded audible pause position")
    }

    func test44100SeekDuringPlaybackStaysCalibratedWithoutForwardJump() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song441 = try makeToneWAV(in: dir, name: "seek_441.wav", seconds: 8.0, channels: 2, sampleRate: 44_100, amplitude: 0.4)

        let (reported, expected) = try await Task { @PlaybackAudioActor () -> (Double, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            try graph.ensureEngineRunning()
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            // Advance offline 48kHz engine ~10.6s (1000 slices) so an uncalibrated 44.1kHz playerTime
            // would jump forward by ~0.94s on seek.
            try graph.withEngineLock {
                for _ in 0..<1000 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            let file = try AVAudioFile(forReading: song441)
            let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 1, initialPosition: 0.2)
            node.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<6 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            _ = node.engineTime

            // Seek while actively playing -> scheduleFrom stops playerNode and must reset isPlayingState
            // so startEngineAndNodeIfNeeded re-anchors manualStartEngineSample.
            let seekStartEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node.seek(to: 1.5)
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<8 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            let seekEndEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node.engineTime ?? -1
            let expected = 1.5 + Double(seekEndEngineSample - seekStartEngineSample) / 48_000.0
            node.stopAndClean()
            return (reported, expected)
        }.value

        XCTAssertEqual(reported, expected, accuracy: 0.03,
                       "Seeking a 44.1kHz local file during playback must stay calibrated without jumping forward")
    }

    func testSequential96kHzLocalFileNodeRendersImmediatelyAfterPrior96kHzNode() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first96 = try makeToneWAV(in: dir, name: "first_96k.wav", seconds: 4.0, channels: 2, sampleRate: 96_000, amplitude: 0.5)
        let second96 = try makeToneWAV(in: dir, name: "second_96k.wav", seconds: 4.0, channels: 2, sampleRate: 96_000, amplitude: 0.5)

        let metrics = try await Task { @PlaybackAudioActor () -> (Double, Double, Float) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            try graph.ensureEngineRunning()
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            // Play first 96kHz node for ~1.1s (100 slices) so its own mixer bus advances at 96kHz.
            let file1 = try AVAudioFile(forReading: first96)
            let node1 = try LocalFilePlaybackNode(file: file1, graph: graph, volume: 1, initialPosition: 0)
            node1.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<100 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            _ = node1.engineTime
            node1.stopAndClean()

            // Attach and play a brand-new second 96kHz node on the same running engine.
            // Without per-node bus clock isolation, node2 would inherit node1's 96kHz sample clock
            // and sit completely silent for ~1.1s.
            let file2 = try AVAudioFile(forReading: second96)
            let node2 = try LocalFilePlaybackNode(file: file2, graph: graph, volume: 1, initialPosition: 0.2)
            let startEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node2.play()
            graph.stopOutput()

            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<4 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let endEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node2.engineTime ?? -1
            let expected = 0.2 + Double(endEngineSample - startEngineSample) / 48_000.0
            node2.stopAndClean()
            return (reported, expected, peak)
        }.value

        XCTAssertGreaterThan(metrics.2, 0.05, "Second 96kHz Hi-Res node must render non-zero audio immediately on slice 1")
        XCTAssertEqual(metrics.0, metrics.1, accuracy: 0.02, "Second 96kHz node clock must stay calibrated")
    }

    func testExitingSingAlong44100To44100LocalOriginalProducesAudioImmediatelyWithoutFakeProgress() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let acc441 = try makeToneWAV(in: dir, name: "sing_441_4ch.wav", seconds: 10.0, channels: 4, sampleRate: 44_100, amplitude: 0.45)
        let orig441 = try makeToneWAV(in: dir, name: "orig_441_2ch.wav", seconds: 10.0, channels: 2, sampleRate: 44_100, amplitude: 0.5)

        let metrics = try await Task { @PlaybackAudioActor () -> (Float, Double, Double, Bool) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            // Pre-run the offline 48kHz engine by ~32 seconds (3000 slices) so `currentEngineSample`
            // (1,536,000) and `currentEngineSample * 44100/48000` (1,411,200) diverge by ~2.6 seconds,
            // then play 44.1kHz sing-along so a 44.1kHz track is actively connected to `mainMixerNode`
            // when exiting to the 44.1kHz local original.
            try backend.graph.ensureEngineRunning()
            let renderFormat = backend.graph.engine.manualRenderingFormat
            let renderBuf = AVAudioPCMBuffer(pcmFormat: renderFormat, frameCapacity: 512)!
            try backend.graph.withEngineLock {
                for _ in 0..<3000 {
                    _ = try backend.graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            let acc = PlaybackResource(
                url: acc441,
                quality: "exhigh",
                songID: "exit-441-silent",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.3)
            )
            backend.load(resource: acc, next: nil, position: 1.0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            for _ in 0..<150 {
                if backend.effectivePlaybackRate(at: backend.player.currentPlaybackTime) > 0 { break }
                try await Task.sleep(for: .milliseconds(10))
            }

            let preExitElapsed = backend.player.currentPlaybackTime ?? 1.0
            let offSnap = try await backend.replaceResource(
                resource: PlaybackResource(url: orig441, quality: "lossless", songID: "exit-441-silent"),
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 3,
                fallbackElapsed: preExitElapsed,
                fadesTransition: true,
                onSwapped: { _ in true }
            )

            // Pause background pump and directly inspect rendered PCM from the newly promoted 44.1kHz local original.
            backend.graph.stopOutput()
            let beforeTime = backend.player.enginePlaybackTime ?? -1
            var peak: Float = 0
            try backend.graph.withEngineLock {
                for _ in 0..<6 {
                    _ = try backend.graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = backend.player.enginePlaybackTime ?? -1
            return (peak, beforeTime, afterTime, backend.currentResource?.isSingAlong == false && offSnap.playbackRate > 0)
        }.value

        XCTAssertTrue(metrics.3, "Replacement must finish on the original track with active playback")
        XCTAssertGreaterThan(metrics.0, 0.1,
                             "44.1kHz local original must immediately output audible PCM after exiting 44.1kHz sing-along")
        XCTAssertGreaterThan(metrics.2, metrics.1 + 0.04,
                             "Original local track clock must genuinely advance across rendered slices")
    }

    func testFutureScheduledLocalNodeDoesNotReportFakeAdvanceBeforeStart() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orig441 = try makeToneWAV(in: dir, name: "future_441.wav", seconds: 6.0, channels: 2, sampleRate: 44_100, amplitude: 0.5)

        let (beforeStartTime, beforeStartPeak, afterStartTime, afterStartPeak) = try await Task { @PlaybackAudioActor () -> (Double, Float, Double, Float) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            try graph.ensureEngineRunning()
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            let file = try AVAudioFile(forReading: orig441)
            let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 1, initialPosition: 1.0)

            // Establish spatial anchor so hostTime -> targetEngineSample maps ~0.5s into the future.
            try graph.startOutputIfNeeded(didStartEngine: true)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            node.play(atHostTime: futureHostTime)
            graph.stopOutput()

            // Render ~0.1s (10 slices) well before the +0.5s scheduled start: must stay silent AND report anchored 1.0s.
            var earlyPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            earlyPeak = max(earlyPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let earlyTime = node.engineTime ?? -1

            // Render past the +0.5s scheduled start (~0.55s more = 52 slices): must now output audio AND advance past 1.0s.
            var latePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            latePeak = max(latePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let lateTime = node.engineTime ?? -1
            node.stopAndClean()
            return (earlyTime, earlyPeak, lateTime, latePeak)
        }.value

        XCTAssertLessThan(beforeStartPeak, 0.001, "Node must remain silent before its scheduled start time")
        XCTAssertEqual(beforeStartTime, 1.0, accuracy: 0.001,
                       "Node must not fabricate forward progress while playerTime.sampleTime < 0")
        XCTAssertGreaterThan(afterStartPeak, 0.1, "Node must output audible PCM once scheduled start time passes")
        XCTAssertGreaterThan(afterStartTime, 1.1, "Node clock must advance normally after audible start")
    }

    func testCrossfadeUsesRenderHeadSoShortCrossfadeStartsAtRenderOverlap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "xfade_a.wav", seconds: 4.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)
        let songB = try makeToneWAV(in: dir, name: "xfade_b.wav", seconds: 4.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)

        let (startedFadeBeforeSpeakerWindow, outgoingVolumeNearEOF) = try await Task { @PlaybackAudioActor () -> (Bool, Float) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.setCrossfadeEnabled(true, sequence: 1)
            backend.setCrossfadeDuration(1.0, sequence: 2)
            backend.load(
                resource: PlaybackResource(url: songA, quality: "lossless", songID: "a"),
                next: PlaybackResource(url: songB, quality: "lossless", songID: "b"),
                position: 2.6,
                generation: 1,
                sequence: 3
            )
            backend.play(generation: 1, sequence: 4)
            try await backend.player.waitUntilReady()

            // Wait until the render head enters the final 1.0s overlap (>= 3.05s) while speaker time
            // is still ~0.5s earlier (< 2.8s). `updateFade` must arm using render head time.
            for _ in 0..<120 {
                if (backend.player.enginePlaybackTime ?? 0) >= 3.05 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let speakerTime = backend.player.currentPlaybackTime ?? 0
            let renderTime = backend.player.enginePlaybackTime ?? 0
            backend.updateFade(elapsed: speakerTime, duration: 4.0)
            let armedEarly = backend.isCrossfading && speakerTime < 3.0 && renderTime >= 3.0

            // Advance render head close to EOF (~3.9s) and verify outgoing volume is nearly faded out.
            for _ in 0..<150 {
                let enginePos = backend.player.enginePlaybackTime ?? 0
                backend.updateFade(elapsed: backend.player.currentPlaybackTime, duration: 4.0)
                if enginePos >= 3.85 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            return (armedEarly, backend.player.volume)
        }.value

        XCTAssertTrue(startedFadeBeforeSpeakerWindow,
                      "Crossfade must arm against render-head time instead of speaker-delayed currentPlaybackTime")
        XCTAssertLessThan(outgoingVolumeNearEOF, 0.35,
                          "Short 1s crossfade must nearly finish fading out before render head reaches EOF")
    }

    func testAutoMixToggleDuringPauseFadeNeverLeavesOutputVolumeZero() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "vol_a.wav", seconds: 4.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)

        let finalVolume = try await Task { @PlaybackAudioActor () -> Float in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.load(
                resource: PlaybackResource(url: songA, quality: "lossless", songID: "vol-a"),
                next: nil, position: 0, generation: 1, sequence: 1
            )
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            try await Task.sleep(for: .milliseconds(40))

            // Start smooth pause fade, then toggle AutoMix during the 34ms fade window and resume.
            backend.pause(generation: 1, sequence: 3)
            backend.setAutoMixEnabled(true, sequence: 4)
            backend.play(generation: 1, sequence: 5)
            try await Task.sleep(for: .milliseconds(60))
            return backend.graph.outputVolume
        }.value

        XCTAssertGreaterThanOrEqual(finalVolume, 0.99,
                                    "Resuming after toggling AutoMix during pause fade must restore full outputVolume")
    }

    func test44100AutoMixFutureStartOnRunningEngineDoesNotJumpClockAhead() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let trackA = try makeToneWAV(in: dir, name: "am_future_a_441.wav", seconds: 40.0, channels: 2, sampleRate: 44_100, amplitude: 0.4)
        let trackB = try makeToneWAV(in: dir, name: "am_future_b_441.wav", seconds: 10.0, channels: 2, sampleRate: 44_100, amplitude: 0.5)

        let (beforeStartTime, beforeStartPeak, afterStartTime, afterStartPeak) = try await Task { @PlaybackAudioActor () -> (Double, Float, Double, Float) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            // Advance the 48kHz manual rendering engine ~32 seconds with an active 44.1kHz AutoMix track on slot 0,
            // so `currentEngineSample` (~1.54M) and `scaledCurrent` (~1.41M) diverge by ~2.9 seconds.
            let fileA = try AVAudioFile(forReading: trackA)
            let nodeA = try LocalFilePlaybackNode(file: fileA, graph: graph, volume: 1, initialPosition: 0)
            nodeA.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<3000 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            // Silence slot 0 and flush mixer/limiter tail so peak measurements reflect slot 1 cleanly.
            nodeA.volume = 0
            nodeA.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            // Establish spatial anchor so hostTime -> targetEngineSample maps +0.5s into the future.
            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let fileB = try AVAudioFile(forReading: trackB)
            let nodeB = try LocalFilePlaybackNode(file: fileB, graph: graph, volume: 1, initialPosition: 0.48)
            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            nodeB.play(atHostTime: futureHostTime)
            graph.stopOutput()

            // Render ~0.1s (10 slices) well before +0.5s: must remain silent and stay near 0.48s (not +2.9s ahead).
            var earlyPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            earlyPeak = max(earlyPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let earlyTime = nodeB.engineTime ?? -1

            // Render past +0.5s (~0.55s more = 52 slices): must output audio and report ~0.63s (not +3.5s).
            var latePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            latePeak = max(latePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let lateTime = nodeB.engineTime ?? -1
            nodeB.stopAndClean()
            nodeA.stopAndClean()
            return (earlyTime, earlyPeak, lateTime, latePeak)
        }.value

        XCTAssertLessThan(beforeStartPeak, 0.02,
                          "44.1kHz AutoMix incoming track must stay silent before its scheduled future start time")
        XCTAssertEqual(beforeStartTime, 0.48, accuracy: 0.01,
                       "44.1kHz AutoMix incoming track must not jump seconds ahead on an active 48kHz engine")
        XCTAssertGreaterThan(afterStartPeak, 0.05,
                             "44.1kHz AutoMix incoming track must output audio once its scheduled start passes")
        XCTAssertEqual(afterStartTime, 0.64, accuracy: 0.15,
                       "44.1kHz AutoMix incoming track clock must stay aligned with actual audio after scheduled start")
    }

    func test44100SeekAfterAutoMixPitchStretchRendersImmediatelyWithoutClockDesync() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song441 = try makeToneWAV(in: dir, name: "am_seek_441.wav", seconds: 30.0, channels: 2, sampleRate: 44_100, amplitude: 0.45)

        let (reported, expected, peak) = try await Task { @PlaybackAudioActor () -> (Double, Double, Float) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let file = try AVAudioFile(forReading: song441)
            let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 1, initialPosition: 0)
            let effects = try XCTUnwrap(node.effects)

            // Simulate a 14-second tempo-stretched AutoMix transition (pitch.rate = 0.85 -> 1.0)
            // followed by AutoMix promotion reset (pitch.rate = 1, pitch.bypass = true).
            let plan = AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 10,
                incomingStartTime: 0,
                duration: 14,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: 0.85,
                outgoingEndGainScale: 1,
                incomingStartGainScale: 1,
                styleID: .bassSwap,
                inStartDelay: 0,
                beatSeconds: 0.5,
                echoDelaySeconds: 0.375
            )
            effects.prepareForTransition(plan, deck: .incoming)
            effects.apply(plan, deck: .incoming, progress: 0.5)
            node.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<1300 { // ~13.9s at rate 0.85 -> accumulates ~2.1s pitch clock drift
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            effects.reset()
            try graph.withEngineLock {
                for _ in 0..<50 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            _ = node.engineTime

            // Now seek (e.g., tapping a lyric line after AutoMix promoted the track).
            let seekStartEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node.seek(to: 5.0)
            graph.stopOutput()

            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<12 { // ~128ms
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let seekEndEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node.engineTime ?? -1
            let expected = 5.0 + Double(seekEndEngineSample - seekStartEngineSample) / 48_000.0
            node.stopAndClean()
            return (reported, expected, peak)
        }.value

        XCTAssertGreaterThan(peak, 0.05,
                             "Seeking a 44.1kHz track after AutoMix pitch stretching must output audio immediately instead of stalling in silence")
        XCTAssertEqual(reported, expected, accuracy: 0.04,
                       "Seeking a 44.1kHz track after AutoMix pitch stretching must stay synced to the target position without lyrics/clock drift")
    }

    func testReusedAutoMixSlotAfterPitchStretchDoesNotDriftNextTrack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song1 = try makeToneWAV(in: dir, name: "am_reuse_1.wav", seconds: 25.0, channels: 2, sampleRate: 44_100, amplitude: 0.45)
        let song2 = try makeToneWAV(in: dir, name: "am_reuse_2.wav", seconds: 25.0, channels: 2, sampleRate: 44_100, amplitude: 0.45)

        let (reported, expected, peak) = try await Task { @PlaybackAudioActor () -> (Double, Double, Float) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            // Song 1 uses slot 0 with pitch.rate = 0.85 for ~14s, then releases the slot.
            let file1 = try AVAudioFile(forReading: song1)
            let node1 = try LocalFilePlaybackNode(file: file1, graph: graph, volume: 1, initialPosition: 0)
            let effects1 = try XCTUnwrap(node1.effects)
            let plan = AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 10,
                incomingStartTime: 0,
                duration: 14,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: 0.85,
                outgoingEndGainScale: 1,
                incomingStartGainScale: 1,
                styleID: .bassSwap,
                inStartDelay: 0,
                beatSeconds: 0.5,
                echoDelaySeconds: 0.375
            )
            effects1.prepareForTransition(plan, deck: .incoming)
            effects1.apply(plan, deck: .incoming, progress: 0.5)
            node1.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<1300 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            node1.stopAndClean()

            // Song 2 reuses slot 0 and starts playing from 2.0s.
            let file2 = try AVAudioFile(forReading: song2)
            let node2 = try LocalFilePlaybackNode(file: file2, graph: graph, volume: 1, initialPosition: 2.0)
            let startEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node2.play()
            graph.stopOutput()

            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let endEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node2.engineTime ?? -1
            let expected = 2.0 + Double(endEngineSample - startEngineSample) / 48_000.0
            node2.stopAndClean()
            return (reported, expected, peak)
        }.value

        XCTAssertGreaterThan(peak, 0.05,
                             "A new 44.1kHz track reusing a pitch-stretched AutoMix slot must render audio immediately")
        XCTAssertEqual(reported, expected, accuracy: 0.04,
                       "A new 44.1kHz track reusing a pitch-stretched AutoMix slot must not inherit prior pitch clock drift")
    }

    func test44100SeekAfterFastAutoMixPitchStretchRendersImmediatelyWithoutSilence() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song441 = try makeToneWAV(in: dir, name: "am_seek_fast_441.wav", seconds: 30.0, channels: 2, sampleRate: 44_100, amplitude: 0.45)

        let (reported, expected, peak) = try await Task { @PlaybackAudioActor () -> (Double, Double, Float) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let file = try AVAudioFile(forReading: song441)
            let node = try LocalFilePlaybackNode(file: file, graph: graph, volume: 1, initialPosition: 0)
            let effects = try XCTUnwrap(node.effects)

            // Speed-up AutoMix (pitch.rate = 1.15) pushes pre-reset lastRenderTime ahead of engineSample.
            let plan = AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 10,
                incomingStartTime: 0,
                duration: 14,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: 1.15,
                outgoingEndGainScale: 1,
                incomingStartGainScale: 1,
                styleID: .bassSwap,
                inStartDelay: 0,
                beatSeconds: 0.5,
                echoDelaySeconds: 0.375
            )
            effects.prepareForTransition(plan, deck: .incoming)
            effects.apply(plan, deck: .incoming, progress: 0.5)
            node.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<1300 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            effects.reset()
            try graph.withEngineLock {
                for _ in 0..<50 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            _ = node.engineTime

            let seekStartEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node.seek(to: 5.0)
            graph.stopOutput()

            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            let seekEndEngineSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let reported = node.engineTime ?? -1
            let expected = 5.0 + Double(seekEndEngineSample - seekStartEngineSample) / 48_000.0
            node.stopAndClean()
            return (reported, expected, peak)
        }.value

        XCTAssertGreaterThan(peak, 0.05,
                             "Seeking a 44.1kHz track after a fast (rate > 1) AutoMix must render immediately without stalling on stale lastRenderTime")
        XCTAssertEqual(reported, expected, accuracy: 0.04,
                       "Seeking a 44.1kHz track after a fast (rate > 1) AutoMix must keep lyrics/clock synced to the target position")
    }
}

extension SpatialAudioOutputTests {
    func testOnlineStandbyRendersAfterRoutePause() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for rate: UInt32 in [44_100, 96_000, 48_000] {
            for startPlaybackRate in [1.0, 1.08] {
                let url = try makeToneWAV(in: dir, name: "incoming-\(rate)-\(startPlaybackRate).wav", seconds: 8, sampleRate: rate)
                let (server, base) = try await serveAudio(url)
                defer { server.cancel() }
                let result = try await Task { @PlaybackAudioActor () -> (Float, Float, Double) in
                    let graph = SharedAudioGraph()
                    graph.autoMixEnabled = true
                    let incoming = StreamingPlaybackDeck(graph: graph)
                    defer { incoming.clear(); graph.stop() }
                    let buffer = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
                    incoming.volume = 0
                    incoming.load(url: base.appendingPathComponent("incoming.wav"))
                    try await incoming.waitUntilReady()
                    let lease = AutoMixFileLease(url: url, version: "v", analysisDirectory: dir,
                                                 access: AutoMixFileAccess(), release: {})
                    try graph.ensureEngineRunning()
                    try graph.withEngineLock {
                        for _ in 0..<500 { _ = try graph.engine.renderOffline(512, to: buffer) }
                    }
                    try incoming.stageAutoMixFile(lease, at: 1)
                    try graph.withEngineLock {
                        for _ in 0..<3000 { _ = try graph.engine.renderOffline(512, to: buffer) }
                    }
                    incoming.pause()
                    graph.pause()
                    try graph.startIfNeeded()
                    for _ in 0..<80 {
                        if graph.lastRenderHostTime != nil { break }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let plan = AutoMixTransitionPlan(
                        kind: .smart,
                        outgoingStartTime: 10,
                        incomingStartTime: 1,
                        duration: 6,
                        outgoingEndPlaybackRate: 1.0,
                        incomingStartPlaybackRate: startPlaybackRate,
                        outgoingEndGainScale: 1,
                        incomingStartGainScale: 1,
                        styleID: .bassSwap,
                        inStartDelay: 0,
                        beatSeconds: 0.5,
                        echoDelaySeconds: 0
                    )
                    incoming.effects?.prepareForTransition(plan, deck: .incoming)
                    incoming.effects?.apply(plan, deck: .incoming, progress: 0.5)
                    let current = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
                    let start = try XCTUnwrap(graph.hostTime(forEngineSampleTime: current + 24_000))
                    incoming.volume = 1
                    XCTAssertTrue(incoming.scheduleStagedAutoMixFile(at: start))
                    graph.stopOutput()
                    var handoffPeak: Float = 0
                    try graph.withEngineLock {
                        for n in 0..<70 {
                            _ = try graph.engine.renderOffline(512, to: buffer)
                            if n > 53, let ch = buffer.floatChannelData?[0] {
                                for i in 0..<Int(buffer.frameLength) { handoffPeak = max(handoffPeak, abs(ch[i])) }
                            }
                        }
                    }
                    let handoffTime = incoming.enginePlaybackTime ?? -1
                    incoming.effects?.apply(plan, deck: .incoming, progress: 1)
                    incoming.commitStagedAutoMixFile()
                    var postCommitPeak: Float = 0
                    try graph.withEngineLock {
                        for _ in 0..<16 {
                            _ = try graph.engine.renderOffline(512, to: buffer)
                            if let ch = buffer.floatChannelData?[0] {
                                for i in 0..<Int(buffer.frameLength) { postCommitPeak = max(postCommitPeak, abs(ch[i])) }
                            }
                        }
                    }
                    return (handoffPeak, postCommitPeak, handoffTime)
                }.value
                XCTAssertGreaterThan(result.0, 0.05, "No audio after scheduled handoff at \(rate) Hz (rate \(startPlaybackRate))")
                XCTAssertGreaterThan(result.1, 0.05, "No audio after committing staged AutoMix file at \(rate) Hz (rate \(startPlaybackRate))")
                let expectedElapsed = 1.0 + 0.246 * startPlaybackRate
                XCTAssertEqual(result.2, expectedElapsed, accuracy: 0.12, "Unexpected playback clock at \(rate) Hz (rate \(startPlaybackRate))")
            }
        }
    }

    func testLocalStandbyRendersAfterLongPreload() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for rate: UInt32 in [44_100, 96_000, 48_000] {
            for scheduledFuture in [true, false] {
                let url = try makeToneWAV(in: dir, name: "local-standby-\(rate)-\(scheduledFuture).wav", seconds: 8, sampleRate: rate)
                let result = try await Task { @PlaybackAudioActor () -> (Float, Double, Double) in
                    let graph = SharedAudioGraph()
                    graph.autoMixEnabled = true
                    let incoming = StreamingPlaybackDeck(graph: graph)
                    defer { incoming.clear(); graph.stop() }
                    let buffer = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
                    try graph.ensureEngineRunning()
                    try graph.withEngineLock {
                        for _ in 0..<500 { _ = try graph.engine.renderOffline(512, to: buffer) }
                    }
                    incoming.volume = 1
                    incoming.load(url: url, position: 1)
                    try await incoming.waitUntilReady()
                    try graph.withEngineLock {
                        for _ in 0..<3000 { _ = try graph.engine.renderOffline(512, to: buffer) }
                    }
                    if scheduledFuture {
                        try graph.startIfNeeded()
                        for _ in 0..<80 {
                            if graph.lastRenderHostTime != nil { break }
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        let current = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
                        let start = try XCTUnwrap(graph.hostTime(forEngineSampleTime: current + 24_000))
                        let resolvedStartSample = try XCTUnwrap(graph.engineSampleTime(forHostTime: start))
                        incoming.play(atHostTime: start)
                        graph.stopOutput()
                        var peak: Float = 0
                        try graph.withEngineLock {
                            for n in 0..<70 {
                                _ = try graph.engine.renderOffline(512, to: buffer)
                                if n > 53, let ch = buffer.floatChannelData?[0] {
                                    for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(ch[i])) }
                                }
                            }
                        }
                        let endSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
                        let expected = 1.0 + Double(endSample - resolvedStartSample) / 48_000.0
                        return (peak, incoming.enginePlaybackTime ?? -1, expected)
                    } else {
                        let startSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
                        incoming.play()
                        graph.stopOutput()
                        var peak: Float = 0
                        try graph.withEngineLock {
                            for _ in 0..<24 {
                                _ = try graph.engine.renderOffline(512, to: buffer)
                                if let ch = buffer.floatChannelData?[0] {
                                    for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(ch[i])) }
                                }
                            }
                        }
                        let endSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
                        let expected = 1.0 + Double(endSample - startSample) / 48_000.0
                        return (peak, incoming.enginePlaybackTime ?? -1, expected)
                    }
                }.value
                XCTAssertGreaterThan(result.0, 0.05, "No audio after local standby handoff at \(rate) Hz (future=\(scheduledFuture))")
                XCTAssertEqual(result.1, result.2, accuracy: 0.1, "Unexpected local standby playback clock at \(rate) Hz (future=\(scheduledFuture))")
            }
        }
    }

    func testExitingSingAlongWithAutoMixEnabledCrossfadesWithoutPreFadeDrift() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for rate: UInt32 in [44_100, 48_000, 96_000] {
            let origURL = try makeToneWAV(in: dir, name: "am_sing_orig_\(rate).wav", seconds: 10.0, channels: 2, sampleRate: rate)
            let accURL = try makeToneWAV(in: dir, name: "am_sing_acc_\(rate).wav", seconds: 10.0, channels: 4, sampleRate: rate)
            let (server, base) = try await serveAudio(accURL)
            defer { server.cancel() }

            let recordedSnapshots = Mutex<[PlaybackBackendSnapshot]>([])
            let result = try await Task { @PlaybackAudioActor () -> (PlaybackAudioBackend.ReplacementAbortReason, Double, Double, Double, Bool) in
                let graph = SharedAudioGraph()
                graph.autoMixEnabled = true
                let backend = PlaybackAudioBackend(graph: graph)
                backend.bootstrap(onSnapshot: { snapshot in
                    recordedSnapshots.withLock { $0.append(snapshot) }
                }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
                defer { backend.shutdown() }

                let original = PlaybackResource(url: origURL, quality: "lossless", songID: "am-sing-\(rate)")
                backend.load(resource: original, next: nil, position: 1.0, generation: 1, sequence: 1)
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                for _ in 0..<150 {
                    if backend.effectivePlaybackRate(at: backend.player.currentPlaybackTime) > 0 { break }
                    try await Task.sleep(for: .milliseconds(10))
                }

                // Enter sing-along (online 4-channel stream) with AutoMix enabled
                let acc = PlaybackResource(
                    url: base.appendingPathComponent("acc.wav"),
                    quality: "exhigh",
                    songID: "am-sing-\(rate)",
                    disablesAutoMix: true,
                    channelMix: .fourChannelSingAlong(initialVocalLevel: 0.35)
                )
                let preEnter = try XCTUnwrap(backend.player.currentPlaybackTime)
                _ = try await backend.replaceResource(
                    resource: acc,
                    expectedGeneration: 1,
                    nextGeneration: 2,
                    sequence: 3,
                    fallbackElapsed: preEnter,
                    fadesTransition: true,
                    onSwapped: { _ in true }
                )

                // Exit sing-along back to cached local original file with AutoMix enabled
                recordedSnapshots.withLock { $0.removeAll() }
                let preExitElapsed = try XCTUnwrap(backend.player.currentPlaybackTime)
                let preExitUptime = ProcessInfo.processInfo.systemUptime
                let offSnap = try await backend.replaceResource(
                    resource: original,
                    expectedGeneration: 2,
                    nextGeneration: 3,
                    sequence: 4,
                    fallbackElapsed: preExitElapsed,
                    fadesTransition: true,
                    onSwapped: { _ in true }
                )
                let expectedElapsed = preExitElapsed + (offSnap.hostTimestamp - preExitUptime)
                return (
                    backend.lastReplacementAbortReason,
                    offSnap.elapsed ?? -1,
                    expectedElapsed,
                    offSnap.playbackRate,
                    backend.currentResource?.isSingAlong == false
                )
            }.value

            let swapSnapshots = recordedSnapshots.withLock { $0 }
            XCTAssertEqual(result.0, .none, "Exiting sing-along at \(rate) Hz with AutoMix enabled must not abort crossfade")
            XCTAssertFalse(swapSnapshots.contains { $0.playbackRate == 0 },
                           "Exiting sing-along at \(rate) Hz with AutoMix enabled must keep continuous playback without stopping output")
            XCTAssertEqual(result.1, result.2, accuracy: 0.05,
                           "Exiting sing-along at \(rate) Hz with AutoMix enabled must keep clock continuous without jump")
            XCTAssertGreaterThan(result.3, 0)
            XCTAssertTrue(result.4)
        }
    }

    // MARK: - Phase 3a: StreamingPlaybackDeck 48 kHz Base Alignment Regression Tests

    private func makeCustomToneWAV(
        in dir: URL,
        name: String,
        sampleRate: UInt32,
        channels: UInt16,
        frameCount: Int,
        generator: (_ frame: Int, _ channel: Int) -> Float
    ) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let blockAlign = Int(channels) * 4
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataBytes = UInt32(frameCount * blockAlign)
        var data = Data(capacity: 44 + Int(dataBytes))
        data.append(Data("RIFF".utf8))
        var chunkSize = UInt32(36 + dataBytes).littleEndian
        data.append(Data(bytes: &chunkSize, count: 4))
        data.append(Data("WAVEfmt ".utf8))
        var fmtSize = UInt32(16).littleEndian
        data.append(Data(bytes: &fmtSize, count: 4))
        var audioFormat = UInt16(3).littleEndian // IEEE Float32
        data.append(Data(bytes: &audioFormat, count: 2))
        var ch = channels.littleEndian
        data.append(Data(bytes: &ch, count: 2))
        var sr = sampleRate.littleEndian
        data.append(Data(bytes: &sr, count: 4))
        var br = byteRate.littleEndian
        data.append(Data(bytes: &br, count: 4))
        var ba = UInt16(blockAlign).littleEndian
        data.append(Data(bytes: &ba, count: 2))
        var bps = UInt16(32).littleEndian
        data.append(Data(bytes: &bps, count: 2))
        data.append(Data("data".utf8))
        var ds = dataBytes.littleEndian
        data.append(Data(bytes: &ds, count: 4))

        var samples = [Float](repeating: 0, count: frameCount * Int(channels))
        for frame in 0..<frameCount {
            let base = frame * Int(channels)
            for channel in 0..<Int(channels) {
                samples[base + channel] = generator(frame, channel)
            }
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
        return url
    }

    func testStreamingPlaybackDeckAlignsFFmpegRenderRateTo48kHzAcrossInputRates() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for rate: UInt32 in [44_100, 48_000, 96_000] {
            let wav = try makeToneWAV(in: dir, name: "stream_align_\(rate).wav", seconds: 4.0, channels: 2, sampleRate: rate, frequency: 880, amplitude: 0.45)
            let (server, base) = try await serveAudio(wav)
            defer { server.cancel() }

            let metrics = try await Task { @PlaybackAudioActor () -> (Double?, Bool, Float, Double, Double, Float, Double, Double) in
                let graph = SharedAudioGraph()
                defer { graph.stop() }
                let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
                let deck = StreamingPlaybackDeck(graph: graph)
                defer { deck.clear() }

                deck.load(url: base.appendingPathComponent("song.wav"), position: 0)
                deck.play()
                try await deck.waitUntilReady()
                for _ in 0..<100 where deck.rate == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }

                let renderRate = deck.streamRenderSampleRate
                let usesFFmpeg = deck.localNode == nil
                graph.stopOutput()
                let startTime = deck.enginePlaybackTime ?? 0
                var initialPeak: Float = 0
                try graph.withEngineLock {
                    for _ in 0..<16 {
                        _ = try graph.engine.renderOffline(512, to: renderBuf)
                        if let ch0 = renderBuf.floatChannelData?[0] {
                            for i in 0..<Int(renderBuf.frameLength) {
                                initialPeak = max(initialPeak, abs(ch0[i]))
                            }
                        }
                    }
                }
                let elapsedAfter16Slices = (deck.enginePlaybackTime ?? 0) - startTime
                let expectedDelta = Double(16 * 512) / SharedAudioGraph.renderSampleRate

                // Mid-playback pause -> seek -> resume at 48 kHz.
                deck.pause()
                deck.seek(to: 2.0)
                try await deck.waitUntilReady()
                deck.play()
                for _ in 0..<100 where deck.rate == 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                graph.stopOutput()
                let postSeekStart = deck.enginePlaybackTime ?? -1
                var postSeekPeak: Float = 0
                try graph.withEngineLock {
                    for _ in 0..<8 {
                        _ = try graph.engine.renderOffline(512, to: renderBuf)
                        if let ch0 = renderBuf.floatChannelData?[0] {
                            for i in 0..<Int(renderBuf.frameLength) {
                                postSeekPeak = max(postSeekPeak, abs(ch0[i]))
                            }
                        }
                    }
                }
                let postSeekEnd = deck.enginePlaybackTime ?? -1
                return (renderRate, usesFFmpeg, initialPeak, elapsedAfter16Slices, expectedDelta, postSeekPeak, postSeekStart, postSeekEnd - postSeekStart)
            }.value

            XCTAssertEqual(metrics.0, SharedAudioGraph.renderSampleRate, "StreamingPlaybackDeck must align FFmpeg output to 48 kHz for \(rate) Hz input")
            XCTAssertTrue(metrics.1, "HTTP stream must exercise FFmpeg path")
            XCTAssertGreaterThan(metrics.2, 0.2, "Aligned 48 kHz stream must output audible PCM for \(rate) Hz input")
            XCTAssertEqual(metrics.3, metrics.4, accuracy: 0.03, "48 kHz stream clock must advance 1:1 with engine slices for \(rate) Hz input")
            XCTAssertGreaterThan(metrics.5, 0.2, "Post-seek 48 kHz stream must output audible PCM for \(rate) Hz input")
            XCTAssertGreaterThanOrEqual(metrics.6, 1.95, "Post-seek 48 kHz stream must start at or after 2.0s for \(rate) Hz input")
            XCTAssertLessThan(metrics.6, 2.75, "Post-seek 48 kHz stream must not jump far past 2.0s for \(rate) Hz input")
            XCTAssertEqual(metrics.7, Double(8 * 512) / SharedAudioGraph.renderSampleRate, accuracy: 0.02,
                           "Post-seek 48 kHz stream clock must advance 1:1 across slices for \(rate) Hz input")
        }
    }

    func testStreamingPlaybackDeckEdgeCasesShortSilenceAndFourChannelAt48kHz() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Ultra-short streaming track (0.08s at 96 kHz -> 48 kHz) completes cleanly.
        let shortURL = try makeToneWAV(in: dir, name: "short_stream_96k.wav", seconds: 0.08, channels: 2, sampleRate: 96_000, amplitude: 0.45)
        let (shortServer, shortBase) = try await serveAudio(shortURL)
        defer { shortServer.cancel() }

        let shortEnded = try await Task { @PlaybackAudioActor () -> (Double?, Bool, Bool) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            let deck = StreamingPlaybackDeck(graph: graph)
            defer { deck.clear() }
            var ended = false
            deck.onEnded = { ended = true }
            deck.load(url: shortBase.appendingPathComponent("short.wav"), position: 0)
            deck.play()
            try await deck.waitUntilReady()
            let renderRate = deck.streamRenderSampleRate
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<24 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            for _ in 0..<100 where !ended && !deck.hasFinishedPlayback {
                try await Task.sleep(for: .milliseconds(10))
            }
            return (renderRate, ended || deck.hasFinishedPlayback, deck.error == nil)
        }.value
        XCTAssertEqual(shortEnded.0, SharedAudioGraph.renderSampleRate)
        XCTAssertTrue(shortEnded.1, "Ultra-short 96 kHz stream must finish cleanly at 48 kHz")
        XCTAssertTrue(shortEnded.2)

        // 2. Leading/trailing silence streaming track at 96 kHz -> 48 kHz (1.0s silence + 0.5s tone + 0.5s silence).
        let sr96: UInt32 = 96_000
        let silenceURL = try makeCustomToneWAV(
            in: dir,
            name: "lead_tail_silence_96k.wav",
            sampleRate: sr96,
            channels: 2,
            frameCount: Int(sr96) * 2
        ) { frame, _ in
            let lead = Int(sr96)
            let toneEnd = Int(Double(sr96) * 1.5)
            guard frame >= lead && frame < toneEnd else { return 0 }
            return Float(0.45 * sin(2.0 * Double.pi * 660.0 * Double(frame) / Double(sr96)))
        }
        let (silServer, silBase) = try await serveAudio(silenceURL)
        defer { silServer.cancel() }

        let silenceMetrics = try await Task { @PlaybackAudioActor () -> (Float, Float, Float, Double?, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            let deck = StreamingPlaybackDeck(graph: graph)
            defer { deck.clear() }
            deck.load(url: silBase.appendingPathComponent("silence.wav"), position: 0)
            deck.play()
            try await deck.waitUntilReady()
            let renderRate = deck.streamRenderSampleRate
            graph.stopOutput()
            let startPos = deck.enginePlaybackTime ?? 0
            var rendered: [Float] = []
            rendered.reserveCapacity(200 * 512)
            try graph.withEngineLock {
                for _ in 0..<200 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            rendered.append(ch0[i])
                        }
                    }
                }
            }
            func peakInTrackWindow(_ startSec: Double, _ endSec: Double) -> Float {
                let s = max(0, Int(((startSec - startPos) * SharedAudioGraph.renderSampleRate).rounded()))
                let e = min(rendered.count, Int(((endSec - startPos) * SharedAudioGraph.renderSampleRate).rounded()))
                guard e > s else { return -1 }
                return rendered[s..<e].reduce(Float(0)) { max($0, abs($1)) }
            }
            let leadPeak = peakInTrackWindow(max(startPos + 0.02, 0.50), 0.95)
            let midPeak = peakInTrackWindow(1.05, 1.45)
            let tailPeak = peakInTrackWindow(1.55, 1.95)
            return (leadPeak, midPeak, tailPeak, renderRate, startPos)
        }.value
        XCTAssertEqual(silenceMetrics.3, SharedAudioGraph.renderSampleRate)
        XCTAssertLessThan(silenceMetrics.4, 0.85, "Pre-roll should leave measurable leading silence")
        XCTAssertGreaterThanOrEqual(silenceMetrics.0, 0)
        XCTAssertLessThan(silenceMetrics.0, 0.001, "Leading silence must remain silent at 48 kHz")
        XCTAssertGreaterThan(silenceMetrics.1, 0.25, "Center tone must remain audible at 48 kHz")
        XCTAssertGreaterThanOrEqual(silenceMetrics.2, 0)
        XCTAssertLessThan(silenceMetrics.2, 0.001, "Trailing silence must remain silent at 48 kHz")

        // 3. 4-channel sing-along stream at 48 kHz (fed from 96 kHz 4-channel source) verifies mix & seek.
        let singURL = try makeCustomToneWAV(
            in: dir,
            name: "sing_4ch_96k.wav",
            sampleRate: 96_000,
            channels: 4,
            frameCount: 96_000 * 3
        ) { frame, ch in
            let phase = 2.0 * Double.pi * 500.0 * Double(frame) / 96_000.0
            let wave = Float(sin(phase))
            return (ch < 2) ? 0.25 * wave : 0.45 * wave
        }
        let singMetrics = try await Task { @PlaybackAudioActor () -> (Double?, Float, Float, Double, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            let deck = StreamingPlaybackDeck(graph: graph)
            defer { deck.clear() }
            deck.load(url: singURL, position: 0, channelMix: .fourChannelSingAlong(initialVocalLevel: 0.0))
            deck.play()
            try await deck.waitUntilReady()
            for _ in 0..<100 where deck.rate == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            let renderRate = deck.streamRenderSampleRate
            graph.stopOutput()

            @PlaybackAudioActor
            func measurePeak(slices: Int) throws -> Float {
                var peak: Float = 0
                try graph.withEngineLock {
                    for _ in 0..<slices {
                        _ = try graph.engine.renderOffline(512, to: renderBuf)
                        if let ch0 = renderBuf.floatChannelData?[0] {
                            for i in 0..<Int(renderBuf.frameLength) {
                                peak = max(peak, abs(ch0[i]))
                            }
                        }
                    }
                }
                return peak
            }

            let accOnlyPeak = try measurePeak(slices: 12)
            deck.setVocalLevel(1.0)
            _ = try measurePeak(slices: 10) // settle vocal smoother
            let fullMixPeak = try measurePeak(slices: 8)
            deck.seek(to: 1.5)
            try await deck.waitUntilReady()
            graph.stopOutput()
            let seekStart = deck.enginePlaybackTime ?? -1
            _ = try measurePeak(slices: 6)
            let seekEnd = deck.enginePlaybackTime ?? -1
            return (renderRate, accOnlyPeak, fullMixPeak, seekStart, seekEnd - seekStart)
        }.value

        XCTAssertEqual(singMetrics.0, SharedAudioGraph.renderSampleRate, "4-channel sing-along must render at 48 kHz")
        XCTAssertEqual(singMetrics.1, 0.25, accuracy: 0.04, "Vocal level 0.0 must output accompaniment only")
        XCTAssertEqual(singMetrics.2, 0.70, accuracy: 0.05, "Vocal level 1.0 must output accompaniment + vocals")
        XCTAssertGreaterThanOrEqual(singMetrics.3, 1.45, "4-channel sing-along seek must land near 1.5s")
        XCTAssertLessThan(singMetrics.3, 2.25, "4-channel sing-along seek must not overshoot")
        XCTAssertEqual(singMetrics.4, Double(6 * 512) / SharedAudioGraph.renderSampleRate, accuracy: 0.02,
                       "4-channel sing-along clock must advance 1:1 at 48 kHz")
    }

    // MARK: - Phase 3b: SharedAudioGraph Deadlock Fix & Playback Sub-State Boundary Tests

    func testAttachPlaybackNodeOnUninitializedSharedAudioGraphNeverDeadlocks() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try makeToneWAV(in: dir, name: "fresh_graph_attach.wav", seconds: 2.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)

        // 1. Fresh SharedAudioGraph lifecycle methods (detach/pause/stopForReconfiguration/stop) must not deadlock
        //    even when `graph.engine` was never materialized beforehand.
        let bareLifecycleOK = await Task { @PlaybackAudioActor () -> Bool in
            let graph = SharedAudioGraph()
            let orphan = AVAudioPlayerNode()
            graph.detach(orphan)
            graph.pause()
            graph.stopForReconfiguration()
            graph.stop()
            return true
        }.value
        XCTAssertTrue(bareLifecycleOK)

        // 2. Direct `attachPlaybackNode` on a brand-new SharedAudioGraph (where `configuredEngine == nil`)
        //    must materialize the engine without re-entering `renderState.lock`.
        let directAttach = try await Task { @PlaybackAudioActor () -> (Bool, Float) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let node = AVAudioPlayerNode()
            _ = try graph.attachPlaybackNode(node, format: format, volume: 1.0)
            let attached = node.engine === graph.engine

            let file = try AVAudioFile(forReading: wav)
            try graph.ensureEngineRunning()
            node.scheduleFile(file, at: nil, completionHandler: nil)
            node.play()
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            var peak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<8 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak = max(peak, abs(ch0[i]))
                        }
                    }
                }
            }
            graph.detach(node)
            return (attached, peak)
        }.value
        XCTAssertTrue(directAttach.0, "attachPlaybackNode must attach to the lazily materialized engine without deadlocking")
        XCTAssertGreaterThan(directAttach.1, 0.1, "Attached node on a freshly materialized graph must render audible PCM")

        // 3. Bare StreamingPlaybackDeck.load(...) on a brand-new SharedAudioGraph without pre-touching `graph.engine`.
        let deckLoaded = try await Task { @PlaybackAudioActor () -> Bool in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let deck = StreamingPlaybackDeck(graph: graph)
            defer { deck.clear() }
            deck.load(url: wav, position: 0)
            try await deck.waitUntilReady()
            return deck.localNode != nil && deck.error == nil
        }.value
        XCTAssertTrue(deckLoaded, "StreamingPlaybackDeck.load on an uninitialized SharedAudioGraph must never deadlock")
    }

    func testRouteChangeDuringGaplessArmedWindowConvergesCleanlyWithoutLeakedState() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try makeToneWAV(in: dir, name: "gapless_route_a.wav", seconds: 2.0, channels: 2, sampleRate: 48_000, amplitude: 0.35)
        let songB = try makeToneWAV(in: dir, name: "gapless_route_b.wav", seconds: 3.0, channels: 2, sampleRate: 48_000, amplitude: 0.35)

        // Case 1: Live route configuration change while Gapless is armed must clear stale Gapless scheduling,
        //         keep all sub-states consistent, and still advance cleanly to track B without stalling.
        let liveRouteResult = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Bool, String?) in
            let backend = PlaybackAudioBackend()
            let advancedToB = Mutex(false)
            backend.bootstrap(
                onSnapshot: { _ in },
                onAdvanced: { _, _, snapshot in
                    if snapshot.advancedResource?.songID == "gap-b" {
                        advancedToB.withLock { $0 = true }
                    }
                },
                onFinished: { _, _ in }
            )
            defer { backend.shutdown() }

            backend.load(
                resource: PlaybackResource(url: songA, quality: "lossless", songID: "gap-a"),
                next: PlaybackResource(url: songB, quality: "lossless", songID: "gap-b", prefersGaplessTransition: true),
                position: 0.4,
                generation: 1,
                sequence: 1
            )
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            try await backend.incoming.waitUntilReady()

            for _ in 0..<200 where !backend.transitionPhase.isGaplessArmed {
                try await Task.sleep(for: .milliseconds(15))
            }
            let sawGaplessArmed = backend.transitionPhase.isGaplessArmed
            let armedStartBefore = backend.transitionPhase.gaplessStart
            let incomingSeekCountBefore = backend.incoming.seekCount
            let clockGenBefore = backend.graph.clockGeneration
            guard sawGaplessArmed, armedStartBefore != nil else {
                return (false, false, false, false, false, nil)
            }

            // Inject configuration change right inside the armed Gapless window.
            backend.graph.engine.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: backend.graph.engine)
            for _ in 0..<100 where backend.graph.clockGeneration == clockGenBefore {
                try await Task.sleep(for: .milliseconds(10))
            }
            // Exact queue continuity can re-arm to the same physical end hostTime tick;
            // `cancelGapless()` deterministically rewinds `incoming` (`seekCount > incomingSeekCountBefore`).
            let clearedStaleArm = backend.graph.clockGeneration != clockGenBefore
                && backend.incoming.seekCount > incomingSeekCountBefore
            let holdIdleAfterRouteChange = backend.outputHoldState.isIdle
            let replacementIdleAfterRouteChange = backend.deckReplacementState.isIdle

            // Playback must continue recovering and cleanly hand off to track B.
            for _ in 0..<250 where !advancedToB.withLock({ $0 }) {
                try await Task.sleep(for: .milliseconds(20))
            }
            return (
                sawGaplessArmed,
                clearedStaleArm && backend.transitionPhase.isIdle,
                holdIdleAfterRouteChange && backend.outputHoldState.isIdle,
                replacementIdleAfterRouteChange && backend.deckReplacementState.isIdle,
                advancedToB.withLock { $0 },
                backend.currentResource?.songID
            )
        }.value

        XCTAssertTrue(liveRouteResult.0, "Expected backend to enter .gaplessArmed before injecting route change")
        XCTAssertTrue(liveRouteResult.1, "Route configuration change must clear stale Gapless armed state")
        XCTAssertTrue(liveRouteResult.2, "OutputHoldState must remain idle after route configuration change")
        XCTAssertTrue(liveRouteResult.3, "DeckReplacementState must remain idle after route configuration change")
        XCTAssertTrue(liveRouteResult.4, "Playback must still advance cleanly to track B after route recovery during Gapless window")
        XCTAssertEqual(liveRouteResult.5, "gap-b")

        // Case 2: Route-loss suppression during an active Gapless armed window converges all sub-states to idle.
        let routeLossResult = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Bool) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.load(
                resource: PlaybackResource(url: songA, quality: "lossless", songID: "gap-loss-a"),
                next: PlaybackResource(url: songB, quality: "lossless", songID: "gap-loss-b", prefersGaplessTransition: true),
                position: 0.4,
                generation: 1,
                sequence: 1
            )
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            try await backend.incoming.waitUntilReady()

            for _ in 0..<200 where !backend.transitionPhase.isGaplessArmed {
                try await Task.sleep(for: .milliseconds(15))
            }
            let sawArmed = backend.transitionPhase.isGaplessArmed
            backend.suppressPlaybackForUnavailableRoute()
            for _ in 0..<100 where backend.isPlaying || backend.transitionPhase.isGaplessArmed {
                try await Task.sleep(for: .milliseconds(10))
            }
            return (
                sawArmed,
                !backend.isPlaying,
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.deckReplacementState.isIdle
            )
        }.value

        XCTAssertTrue(routeLossResult.0, "Expected Gapless armed state before route-loss suppression")
        XCTAssertTrue(routeLossResult.1, "Route-loss suppression must pause playback")
        XCTAssertTrue(routeLossResult.2, "TransitionPhase must return to idle on route loss")
        XCTAssertTrue(routeLossResult.3, "OutputHoldState must return to idle on route loss")
        XCTAssertTrue(routeLossResult.4, "DeckReplacementState must return to idle on route loss")
    }

    func testRouteChangeDuringSingAlongReplaceResourceWindowConvergesCleanlyWithoutLeakedCandidate() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orig = try makeToneWAV(in: dir, name: "route_sing_orig.wav", seconds: 6.0, channels: 2, sampleRate: 48_000, amplitude: 0.35)
        let acc = try makeToneWAV(in: dir, name: "route_sing_acc.wav", seconds: 6.0, channels: 4, sampleRate: 48_000, amplitude: 0.35)

        let result = try await Task { @PlaybackAudioActor () -> (Bool, PlaybackAudioBackend.ReplacementAbortReason, Bool, Bool, Bool, Float, Bool) in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            backend.load(
                resource: PlaybackResource(url: orig, quality: "lossless", songID: "sing-route"),
                next: nil,
                position: 0.2,
                generation: 1,
                sequence: 1
            )
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            try await Task.sleep(for: .milliseconds(80))

            let accResource = PlaybackResource(
                url: acc,
                quality: "exhigh",
                songID: "sing-route",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.25)
            )
            let replaceTask = Task { @PlaybackAudioActor in
                try await backend.replaceResource(
                    resource: accResource,
                    expectedGeneration: 1,
                    nextGeneration: 2,
                    sequence: 2,
                    fallbackElapsed: 0.2,
                    fadesTransition: true,
                    onSwapped: { _ in true }
                )
            }

            // Wait until `replaceResource` installs the active replacement candidate, then fire a route change.
            for _ in 0..<200 where !backend.deckReplacementState.isActive {
                try await Task.sleep(for: .milliseconds(2))
            }
            let sawActiveCandidate = backend.deckReplacementState.isActive
            backend.graph.engine.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: backend.graph.engine)

            var threwCancellation = false
            do {
                _ = try await replaceTask.value
            } catch is CancellationError {
                threwCancellation = true
            }

            // Allow configuration-change recovery handler to settle.
            for _ in 0..<50 where backend.deckReplacementState.isActive {
                try await Task.sleep(for: .milliseconds(10))
            }

            return (
                sawActiveCandidate && threwCancellation,
                backend.lastReplacementAbortReason,
                backend.deckReplacementState.isIdle,
                backend.outputHoldState.isIdle,
                backend.transitionPhase.isIdle,
                backend.player.volume,
                backend.isPlaying && backend.player.error == nil
            )
        }.value

        XCTAssertTrue(result.0, "Route configuration change during active replaceResource must cleanly cancel replacement")
        XCTAssertEqual(result.1, .interruptedByTransport, "Route change interruption should allow clean transport retry")
        XCTAssertTrue(result.2, "DeckReplacementState must return to idle with no leaked candidate deck")
        XCTAssertTrue(result.3, "OutputHoldState must remain idle after route-interrupted replacement")
        XCTAssertTrue(result.4, "TransitionPhase must remain idle after route-interrupted replacement")
        XCTAssertEqual(result.5, 1.0, accuracy: 0.001, "Outgoing deck volume must be restored to 1.0")
        XCTAssertTrue(result.6, "Original playing deck must remain healthy after route-interrupted replacement")
    }

    func testMixedDeckCrossSampleRateGaplessHandoffBetweenHTTPStreamAndHiResLocal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stream48kFile = try makeToneWAV(
            in: dir,
            name: "mixed_gapless_stream_48k.wav",
            seconds: 2.2,
            channels: 2,
            sampleRate: 48_000,
            frequency: 440,
            amplitude: 0.35
        )
        let local96kFile = try makeToneWAV(
            in: dir,
            name: "mixed_gapless_local_96k.wav",
            seconds: 2.4,
            channels: 2,
            sampleRate: 96_000,
            frequency: 660,
            amplitude: 0.35
        )

        // Direction 1: 48 kHz FFmpeg HTTP stream -> 96 kHz LocalFilePlaybackNode
        // Exercises the explicit mixed-deck Gapless guard (`player.localNode == nil && incoming.localNode != nil`).
        do {
            let (server, base) = try await serveAudio(stream48kFile)
            defer { server.cancel() }
            let streamURL = base.appendingPathComponent("stream48k.wav")

            let result = try await Task { @PlaybackAudioActor () -> (Bool, Double, Bool, Bool, String?, Double?, Double?, Double?, Double?, Bool, Bool, Bool) in
                let backend = PlaybackAudioBackend()
                let advancedSongID = Mutex<String?>(nil)
                let advancedElapsed = Mutex<Double?>(nil)
                backend.bootstrap(
                    onSnapshot: { _ in },
                    onAdvanced: { _, _, snapshot in
                        advancedSongID.withLock { $0 = snapshot.advancedResource?.songID }
                        advancedElapsed.withLock { $0 = snapshot.elapsed }
                    },
                    onFinished: { _, _ in }
                )
                defer { backend.shutdown() }

                backend.load(
                    resource: PlaybackResource(url: streamURL, quality: "exhigh", songID: "stream-48k"),
                    next: PlaybackResource(url: local96kFile, quality: "hires", songID: "local-96k", prefersGaplessTransition: true),
                    position: 0.5,
                    generation: 1,
                    sequence: 1
                )
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                try await backend.incoming.waitUntilReady()

                let isMixedPair = backend.player.localNode == nil
                    && backend.player.streamRenderSampleRate == 48_000
                    && backend.incoming.localNode?.sampleRate == 96_000

                var sawGaplessArmed = false
                var maxOutgoingTimeBeforeAdvance: Double = 0
                for _ in 0..<260 where advancedSongID.withLock({ $0 }) == nil {
                    if backend.transitionPhase.isGaplessArmed {
                        sawGaplessArmed = true
                    }
                    if let t = backend.player.enginePlaybackTime ?? backend.player.currentPlaybackTime {
                        maxOutgoingTimeBeforeAdvance = max(maxOutgoingTimeBeforeAdvance, t)
                    }
                    try await Task.sleep(for: .milliseconds(15))
                }

                let promotedSampleRate = backend.player.localNode?.sampleRate
                let engineStart = backend.player.enginePlaybackTime
                try await Task.sleep(for: .milliseconds(750))
                let engineLater = backend.player.enginePlaybackTime
                let audibleLater = backend.player.currentPlaybackTime
                let healthyAfterPromote = backend.isPlaying && backend.player.error == nil

                return (
                    isMixedPair,
                    maxOutgoingTimeBeforeAdvance,
                    sawGaplessArmed,
                    healthyAfterPromote,
                    advancedSongID.withLock { $0 },
                    promotedSampleRate,
                    engineStart,
                    engineLater,
                    audibleLater,
                    backend.transitionPhase.isIdle,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle
                )
            }.value

            XCTAssertTrue(result.0, "Expected 48 kHz FFmpeg HTTP stream outgoing paired with 96 kHz LocalFilePlaybackNode incoming")
            XCTAssertTrue(result.2, "Mixed-deck 48 kHz stream -> 96 kHz local Gapless must arm .gaplessArmed from exactEndHostTime")
            XCTAssertGreaterThan(result.1, 1.8, "Outgoing 48 kHz HTTP stream must not cut off early before reaching EOF")
            XCTAssertEqual(result.4, "local-96k", "Must advance cleanly to 96 kHz local track")
            XCTAssertEqual(result.5, 96_000, "Promoted deck must be the 96 kHz LocalFilePlaybackNode")
            XCTAssertTrue(result.3, "Promoted 96 kHz local deck must continue playing cleanly without error")
            let engineStart = try XCTUnwrap(result.6)
            let engineLater = try XCTUnwrap(result.7)
            let audibleLater = try XCTUnwrap(result.8)
            XCTAssertLessThan(engineStart, 0.6, "Promoted 96 kHz local deck must start near track beginning without clock jump")
            XCTAssertGreaterThan(engineLater, engineStart + 0.4, "Promoted 96 kHz local render clock must advance smoothly after handoff")
            XCTAssertGreaterThan(audibleLater, 0.12, "Promoted 96 kHz local audible clock must clear spatial output lead and advance smoothly")
            XCTAssertTrue(result.9, "TransitionPhase must return to idle after mixed-deck Gapless handoff")
            XCTAssertTrue(result.10, "OutputHoldState must remain idle")
            XCTAssertTrue(result.11, "DeckReplacementState must remain idle")
        }

        // Direction 2: 96 kHz LocalFilePlaybackNode -> 48 kHz FFmpeg HTTP stream
        do {
            let (server, base) = try await serveAudio(stream48kFile)
            defer { server.cancel() }
            let streamURL = base.appendingPathComponent("next48k.wav")

            let result = try await Task { @PlaybackAudioActor () -> (Bool, Double, Bool, Bool, String?, Bool, Double?, Double?, Double?, Bool, Bool, Bool) in
                let backend = PlaybackAudioBackend()
                let advancedSongID = Mutex<String?>(nil)
                backend.bootstrap(
                    onSnapshot: { _ in },
                    onAdvanced: { _, _, snapshot in
                        advancedSongID.withLock { $0 = snapshot.advancedResource?.songID }
                    },
                    onFinished: { _, _ in }
                )
                defer { backend.shutdown() }

                backend.load(
                    resource: PlaybackResource(url: local96kFile, quality: "hires", songID: "local-96k"),
                    next: PlaybackResource(url: streamURL, quality: "exhigh", songID: "stream-48k", prefersGaplessTransition: true),
                    position: 0.7,
                    generation: 1,
                    sequence: 1
                )
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                try await backend.incoming.waitUntilReady()

                let isMixedPair = backend.player.localNode?.sampleRate == 96_000
                    && backend.incoming.localNode == nil
                    && backend.incoming.streamRenderSampleRate == 48_000

                var sawGaplessArmed = false
                var maxOutgoingTimeBeforeAdvance: Double = 0
                for _ in 0..<260 where advancedSongID.withLock({ $0 }) == nil {
                    if backend.transitionPhase.isGaplessArmed {
                        sawGaplessArmed = true
                    }
                    if let t = backend.player.enginePlaybackTime ?? backend.player.currentPlaybackTime {
                        maxOutgoingTimeBeforeAdvance = max(maxOutgoingTimeBeforeAdvance, t)
                    }
                    try await Task.sleep(for: .milliseconds(15))
                }

                let promotedIsStream48k = backend.player.localNode == nil
                    && backend.player.streamRenderSampleRate == 48_000
                let engineStart = backend.player.enginePlaybackTime
                try await Task.sleep(for: .milliseconds(750))
                let engineLater = backend.player.enginePlaybackTime
                let audibleLater = backend.player.currentPlaybackTime
                let healthyAfterPromote = backend.isPlaying && backend.player.error == nil

                return (
                    isMixedPair,
                    maxOutgoingTimeBeforeAdvance,
                    sawGaplessArmed,
                    healthyAfterPromote,
                    advancedSongID.withLock { $0 },
                    promotedIsStream48k,
                    engineStart,
                    engineLater,
                    audibleLater,
                    backend.transitionPhase.isIdle,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle
                )
            }.value

            XCTAssertTrue(result.0, "Expected 96 kHz LocalFilePlaybackNode outgoing paired with 48 kHz FFmpeg HTTP stream incoming")
            XCTAssertTrue(result.2, "Mixed-deck 96 kHz local -> 48 kHz stream Gapless must arm .gaplessArmed from 96 kHz exactEndHostTime")
            XCTAssertGreaterThan(result.1, 2.0, "Outgoing 96 kHz local track must play through to EOF before handoff")
            XCTAssertEqual(result.4, "stream-48k", "Must advance cleanly to 48 kHz HTTP stream")
            XCTAssertTrue(result.5, "Promoted deck must be the 48 kHz FFmpeg stream deck")
            XCTAssertTrue(result.3, "Promoted 48 kHz stream deck must continue playing cleanly without error")
            let engineStart = try XCTUnwrap(result.6)
            let engineLater = try XCTUnwrap(result.7)
            let audibleLater = try XCTUnwrap(result.8)
            XCTAssertLessThan(engineStart, 0.6, "Promoted 48 kHz stream deck must start near track beginning")
            XCTAssertGreaterThan(engineLater, engineStart + 0.4, "Promoted 48 kHz stream render clock must advance smoothly after handoff")
            XCTAssertGreaterThan(audibleLater, 0.12, "Promoted 48 kHz stream audible clock must clear spatial output lead and advance smoothly")
            XCTAssertTrue(result.9, "TransitionPhase must return to idle after mixed-deck Gapless handoff")
            XCTAssertTrue(result.10, "OutputHoldState must remain idle")
            XCTAssertTrue(result.11, "DeckReplacementState must remain idle")
        }
    }

    func testMixedDeckCrossSampleRateAutoMixHandoffBetweenHTTPStreamAndHiResLocal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stream48kFile = try makeToneWAV(
            in: dir,
            name: "mixed_am_stream_48k.wav",
            seconds: 6.0,
            channels: 2,
            sampleRate: 48_000,
            frequency: 440,
            amplitude: 0.35
        )
        let local96kFile = try makeToneWAV(
            in: dir,
            name: "mixed_am_local_96k.wav",
            seconds: 6.0,
            channels: 2,
            sampleRate: 96_000,
            frequency: 660,
            amplitude: 0.35
        )

        // Direction 1: 48 kHz FFmpeg HTTP stream -> 96 kHz LocalFilePlaybackNode AutoMix
        do {
            let (server, base) = try await serveAudio(stream48kFile)
            defer { server.cancel() }
            let streamURL = base.appendingPathComponent("am_stream48k.wav")
            let streamSource = AutoMixRemoteSource(version: "v1") {
                AutoMixFileLease(url: stream48kFile, version: "v1", analysisDirectory: dir, access: AutoMixFileAccess(), release: {})
            }

            let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, String?, Double?, Double?, Double?, Double, Bool, Bool, Bool) in
                let graph = SharedAudioGraph()
                graph.autoMixEnabled = true
                let backend = PlaybackAudioBackend(graph: graph) { _, _, _, _, _ in
                    AutoMixTransitionPlan(
                        kind: .smart,
                        outgoingStartTime: 1.4,
                        incomingStartTime: 0.6,
                        duration: 1.6,
                        outgoingEndPlaybackRate: 1.0,
                        incomingStartPlaybackRate: 0.94,
                        styleID: .bassSwap
                    )
                }
                let advancedSongID = Mutex<String?>(nil)
                backend.bootstrap(
                    onSnapshot: { _ in },
                    onAdvanced: { _, _, snapshot in
                        advancedSongID.withLock { $0 = snapshot.advancedResource?.songID }
                    },
                    onFinished: { _, _ in }
                )
                defer { backend.shutdown() }

                backend.load(
                    resource: PlaybackResource(url: streamURL, quality: "exhigh", songID: "am-stream-48k", autoMixSource: streamSource),
                    next: PlaybackResource(url: local96kFile, quality: "hires", songID: "am-local-96k"),
                    position: 0.2,
                    generation: 1,
                    sequence: 1
                )
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                try await backend.incoming.waitUntilReady()

                let isMixedPair = backend.player.localNode == nil
                    && backend.player.streamRenderSampleRate == 48_000
                    && backend.incoming.localNode?.sampleRate == 96_000

                var sawArmed = false
                var sawCrossfading = false
                var sawHandoff = false
                for _ in 0..<320 where advancedSongID.withLock({ $0 }) == nil {
                    if backend.transitionPhase.mixStartHostTime != nil { sawArmed = true }
                    if backend.transitionPhase.isAutoMixCrossfading { sawCrossfading = true }
                    if backend.transitionPhase.mixHandoff != nil { sawHandoff = true }
                    try await Task.sleep(for: .milliseconds(15))
                }

                let promotedSampleRate = backend.player.localNode?.sampleRate
                let postStart = backend.player.currentPlaybackTime
                try await Task.sleep(for: .milliseconds(160))
                let postLater = backend.player.currentPlaybackTime
                let promotedRate = backend.player.effects?.playbackRate ?? 1.0

                return (
                    isMixedPair,
                    sawArmed,
                    sawCrossfading,
                    sawHandoff,
                    advancedSongID.withLock { $0 },
                    promotedSampleRate,
                    postStart,
                    postLater,
                    promotedRate,
                    backend.transitionPhase.isIdle,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle
                )
            }.value

            XCTAssertTrue(result.0, "Expected 48 kHz HTTP stream outgoing paired with 96 kHz LocalFilePlaybackNode incoming")
            XCTAssertTrue(result.1, "48 kHz HTTP stream must arm AutoMix via hostTime(forPlaybackTime:)")
            XCTAssertTrue(result.2, "Mixed-deck AutoMix must enter .autoMixCrossfading")
            XCTAssertTrue(result.3, "Mixed-deck AutoMix must capture handoff during crossfade")
            XCTAssertEqual(result.4, "am-local-96k", "AutoMix must advance cleanly to 96 kHz local track")
            XCTAssertEqual(result.5, 96_000, "Promoted deck must remain 96 kHz LocalFilePlaybackNode")
            let postStart = try XCTUnwrap(result.6)
            let postLater = try XCTUnwrap(result.7)
            XCTAssertGreaterThan(postStart, 1.3, "Promoted 96 kHz local deck must continue from post-blend audible position (incomingStartTime + blend - lead)")
            XCTAssertGreaterThan(postLater, postStart + 0.05, "Promoted 96 kHz local deck must keep advancing cleanly")
            XCTAssertEqual(result.8, 1.0, accuracy: 0.01, "Promoted incoming deck must settle back to 1.0x rate")
            XCTAssertTrue(result.9, "TransitionPhase must return to idle")
            XCTAssertTrue(result.10, "OutputHoldState must remain idle")
            XCTAssertTrue(result.11, "DeckReplacementState must remain idle")
        }

        // Direction 2: 96 kHz LocalFilePlaybackNode -> 48 kHz FFmpeg HTTP stream (staged 48 kHz AutoMix lease)
        do {
            let (server, base) = try await serveAudio(stream48kFile)
            defer { server.cancel() }
            let streamURL = base.appendingPathComponent("am_next_stream48k.wav")
            let streamSource = AutoMixRemoteSource(version: "v2") {
                AutoMixFileLease(url: stream48kFile, version: "v2", analysisDirectory: dir, access: AutoMixFileAccess(), release: {})
            }

            let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, String?, Double?, Double?, Double?, Double, Bool, Bool, Bool) in
                let graph = SharedAudioGraph()
                graph.autoMixEnabled = true
                let backend = PlaybackAudioBackend(graph: graph) { _, _, _, _, _ in
                    AutoMixTransitionPlan(
                        kind: .smart,
                        outgoingStartTime: 1.4,
                        incomingStartTime: 0.5,
                        duration: 1.6,
                        outgoingEndPlaybackRate: 1.0,
                        incomingStartPlaybackRate: 0.94,
                        styleID: .bassSwap
                    )
                }
                let advancedSongID = Mutex<String?>(nil)
                backend.bootstrap(
                    onSnapshot: { _ in },
                    onAdvanced: { _, _, snapshot in
                        advancedSongID.withLock { $0 = snapshot.advancedResource?.songID }
                    },
                    onFinished: { _, _ in }
                )
                defer { backend.shutdown() }

                backend.load(
                    resource: PlaybackResource(url: local96kFile, quality: "hires", songID: "am-local-96k"),
                    next: PlaybackResource(url: streamURL, quality: "exhigh", songID: "am-stream-48k", autoMixSource: streamSource),
                    position: 0.2,
                    generation: 1,
                    sequence: 1
                )
                backend.play(generation: 1, sequence: 2)
                try await backend.player.waitUntilReady()
                try await backend.incoming.waitUntilReady()

                let isMixedPair = backend.player.localNode?.sampleRate == 96_000
                    && backend.incoming.localNode == nil
                    && backend.incoming.streamRenderSampleRate == 48_000

                var sawArmed = false
                var sawCrossfading = false
                var sawHandoff = false
                for _ in 0..<320 where advancedSongID.withLock({ $0 }) == nil {
                    if backend.transitionPhase.mixStartHostTime != nil { sawArmed = true }
                    if backend.transitionPhase.isAutoMixCrossfading { sawCrossfading = true }
                    if backend.transitionPhase.mixHandoff != nil { sawHandoff = true }
                    try await Task.sleep(for: .milliseconds(15))
                }

                let promotedSampleRate = backend.player.localNode?.sampleRate
                let postStart = backend.player.currentPlaybackTime
                try await Task.sleep(for: .milliseconds(160))
                let postLater = backend.player.currentPlaybackTime
                let promotedRate = backend.player.effects?.playbackRate ?? 1.0

                return (
                    isMixedPair,
                    sawArmed,
                    sawCrossfading,
                    sawHandoff,
                    advancedSongID.withLock { $0 },
                    promotedSampleRate,
                    postStart,
                    postLater,
                    promotedRate,
                    backend.transitionPhase.isIdle,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle
                )
            }.value

            XCTAssertTrue(result.0, "Expected 96 kHz LocalFilePlaybackNode outgoing paired with 48 kHz FFmpeg HTTP stream incoming")
            XCTAssertTrue(result.1, "96 kHz local deck must arm AutoMix for staged 48 kHz HTTP stream")
            XCTAssertTrue(result.2, "Mixed-deck 96 kHz local -> staged 48 kHz stream AutoMix must enter .autoMixCrossfading")
            XCTAssertTrue(result.3, "Mixed-deck AutoMix must capture handoff during crossfade")
            XCTAssertEqual(result.4, "am-stream-48k", "AutoMix must advance cleanly to staged 48 kHz track")
            XCTAssertEqual(result.5, 48_000, "Committed staged AutoMix file must play back at 48 kHz")
            let postStart = try XCTUnwrap(result.6)
            let postLater = try XCTUnwrap(result.7)
            XCTAssertGreaterThan(postStart, 1.4, "Promoted staged 48 kHz deck must continue from post-blend position")
            XCTAssertGreaterThan(postLater, postStart + 0.05, "Promoted staged 48 kHz deck must continue advancing cleanly")
            XCTAssertEqual(result.8, 1.0, accuracy: 0.01)
            XCTAssertTrue(result.9, "TransitionPhase must return to idle")
            XCTAssertTrue(result.10, "OutputHoldState must remain idle")
            XCTAssertTrue(result.11, "DeckReplacementState must remain idle")
        }
    }

    func testRecycledBusCrossSampleRateGaplessAndImmediateStartKeepExactTimingAndClock() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song48kA = try makeToneWAV(in: dir, name: "gap_recycle_1_48k.wav", seconds: 40.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)
        let song48kB = try makeToneWAV(in: dir, name: "gap_recycle_2_48k.wav", seconds: 40.0, channels: 2, sampleRate: 48_000, amplitude: 0.4)
        let song441 = try makeToneWAV(in: dir, name: "gap_recycle_3_441.wav", seconds: 8.0, channels: 2, sampleRate: 44_100, amplitude: 0.5)
        let song96k = try makeToneWAV(in: dir, name: "gap_recycle_4_96k.wav", seconds: 8.0, channels: 2, sampleRate: 96_000, amplitude: 0.5)

        // Case 1 (User diagnostics exact scenario, transitions OFF):
        // Song 1 (48 kHz) plays ~32s on Bus 0 -> Song 2 (48 kHz) plays on Bus 1 -> Song 3 (44.1 kHz) prepares on recycled Bus 0
        // alongside active 48 kHz Song 2, then is scheduled +0.5s ahead by Gapless.
        let case1 = try await Task { @PlaybackAudioActor () -> (Float, Double, Float, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let file1 = try AVAudioFile(forReading: song48kA)
            let file2 = try AVAudioFile(forReading: song48kB)
            let file3 = try AVAudioFile(forReading: song441)
            let node1 = try LocalFilePlaybackNode(file: file1, graph: graph, volume: 1, initialPosition: 0)
            let node2 = try LocalFilePlaybackNode(file: file2, graph: graph, volume: 1, initialPosition: 0)
            node1.play()
            graph.stopOutput()

            try graph.withEngineLock {
                for _ in 0..<3000 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            node1.stopAndClean()
            node2.play()
            graph.stopOutput()
            let node3 = try LocalFilePlaybackNode(file: file3, graph: graph, volume: 1, initialPosition: 0)

            try graph.withEngineLock {
                for _ in 0..<140 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            // Silence node2 and flush mixer ramp before measuring node3's pre-start window.
            node2.volume = 0
            node2.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            node3.play(atHostTime: futureHostTime)
            graph.stopOutput()

            var beforePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            beforePeak = max(beforePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let beforeTime = node3.engineTime ?? -1

            var afterPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            afterPeak = max(afterPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = node3.engineTime ?? -1
            node3.stopAndClean()
            node2.stopAndClean()
            return (beforePeak, beforeTime, afterPeak, afterTime)
        }.value

        XCTAssertLessThan(case1.0, 0.001,
                          "Song 3 (44.1kHz) on recycled 48kHz bus must not start early and overlap Song 2 when transitions are off")
        XCTAssertEqual(case1.1, 0.0, accuracy: 0.01,
                       "Song 3 must remain at 0.0s before its scheduled gapless start time (observed \(case1.1)s)")
        XCTAssertGreaterThan(case1.2, 0.1,
                             "Song 3 must start rendering audible PCM once the gapless boundary passes")
        XCTAssertEqual(case1.3, 0.16, accuracy: 0.05,
                       "Song 3 clock must advance from 0s without +2.8s recycled-bus drift (observed \(case1.3)s)")

        // Case 2: 96 kHz Hi-Res Gapless future schedule after sitting prepared for ~2s must NOT start early or jump +2s ahead.
        let case2 = try await Task { @PlaybackAudioActor () -> (Float, Double, Float, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let file1 = try AVAudioFile(forReading: song48kA)
            let file96 = try AVAudioFile(forReading: song96k)
            let node1 = try LocalFilePlaybackNode(file: file1, graph: graph, volume: 1, initialPosition: 0)
            let node96 = try LocalFilePlaybackNode(file: file96, graph: graph, volume: 1, initialPosition: 0)
            node1.play()
            graph.stopOutput()

            // While Song 1 plays ~4s, prepared 96kHz bus ticks at 96kHz while currentEngineSample ticks at 48kHz.
            try graph.withEngineLock {
                for _ in 0..<380 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            node1.volume = 0
            node1.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            node96.play(atHostTime: futureHostTime)
            graph.stopOutput()

            var beforePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            beforePeak = max(beforePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let beforeTime = node96.engineTime ?? -1

            var afterPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            afterPeak = max(afterPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = node96.engineTime ?? -1
            node96.stopAndClean()
            node1.stopAndClean()
            return (beforePeak, beforeTime, afterPeak, afterTime)
        }.value

        XCTAssertLessThan(case2.0, 0.001,
                          "96kHz Hi-Res incoming track must remain silent before its scheduled gapless start")
        XCTAssertEqual(case2.1, 0.0, accuracy: 0.01,
                       "96kHz Hi-Res incoming track must stay at 0.0s before scheduled start (observed \(case2.1)s)")
        XCTAssertGreaterThan(case2.2, 0.1,
                             "96kHz Hi-Res incoming track must output audio after scheduled start")
        XCTAssertEqual(case2.3, 0.16, accuracy: 0.05,
                       "96kHz Hi-Res incoming track clock must advance from 0s without multi-second jump (observed \(case2.3)s)")

        // Case 3: Zero-slice immediate start of 96 kHz Hi-Res on a recycled 44.1 kHz bus + long 44.1 kHz tail seek.
        let long441 = try makeToneWAV(in: dir, name: "gap_long_120s_441.wav", seconds: 120.0, channels: 2, sampleRate: 44_100, amplitude: 0.35)
        let (zeroSlice96Peak, zeroSlice96Time, expected96Time, longSeekTime, expectedLongTime) = try await Task { @PlaybackAudioActor () -> (Float, Double, Double, Double, Double) in
            let graph = SharedAudioGraph()
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let fileLong = try AVAudioFile(forReading: long441)
            let nodeLong = try LocalFilePlaybackNode(file: fileLong, graph: graph, volume: 1, initialPosition: 0)
            nodeLong.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<2500 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            // Seek near the end of the 2-minute 44.1kHz track and verify calibrated tail clock.
            let seekStartSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            nodeLong.seek(to: 118.5)
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            let seekEndSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let tailTime = nodeLong.engineTime ?? -1
            let expectedTail = 118.5 + Double(seekEndSample - seekStartSample) / 48_000.0
            nodeLong.stopAndClean()

            // Immediately create and start a 96kHz track with 0 slices elapsed since init.
            let file96 = try AVAudioFile(forReading: song96k)
            let node96 = try LocalFilePlaybackNode(file: file96, graph: graph, volume: 1, initialPosition: 0.5)
            let start96Sample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            node96.play()
            graph.stopOutput()
            var peak96: Float = 0
            try graph.withEngineLock {
                for _ in 0..<6 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            peak96 = max(peak96, abs(ch0[i]))
                        }
                    }
                }
            }
            let end96Sample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let time96 = node96.engineTime ?? -1
            let expected96 = 0.5 + Double(end96Sample - start96Sample) / 48_000.0
            node96.stopAndClean()
            return (peak96, time96, expected96, tailTime, expectedTail)
        }.value

        XCTAssertEqual(longSeekTime, expectedLongTime, accuracy: 0.03,
                       "Long 44.1kHz track seek near tail must stay calibrated (observed \(longSeekTime)s vs \(expectedLongTime)s)")
        XCTAssertGreaterThan(zeroSlice96Peak, 0.1,
                             "Zero-slice 96kHz immediate start on recycled 44.1kHz bus must output audio on slice 1")
        XCTAssertEqual(zeroSlice96Time, expected96Time, accuracy: 0.03,
                       "Zero-slice 96kHz immediate start clock must advance cleanly from 0.5s (observed \(zeroSlice96Time)s vs \(expected96Time)s)")
    }

    func testMixedSampleRateGaplessChainWithUltraShortSilentEdgesAndMidArmedInterruptions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func makePaddedWAV(name: String, sampleRate: UInt32, leadSilence: Double, toneSeconds: Double, tailSilence: Double) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let leadFrames = Int((leadSilence * Double(sampleRate)).rounded())
            let toneFrames = Int((toneSeconds * Double(sampleRate)).rounded())
            let tailFrames = Int((tailSilence * Double(sampleRate)).rounded())
            let totalFrames = leadFrames + toneFrames + tailFrames
            let channels = 2
            let blockAlign = channels * 2
            let dataBytes = UInt32(totalFrames * blockAlign)
            var data = Data(capacity: 44 + Int(dataBytes))
            data.append(Data("RIFF".utf8))
            var chunkSize = UInt32(36 + dataBytes).littleEndian
            data.append(Data(bytes: &chunkSize, count: 4))
            data.append(Data("WAVEfmt ".utf8))
            var fmtSize = UInt32(16).littleEndian
            data.append(Data(bytes: &fmtSize, count: 4))
            var audioFormat = UInt16(1).littleEndian
            data.append(Data(bytes: &audioFormat, count: 2))
            var ch = UInt16(channels).littleEndian
            data.append(Data(bytes: &ch, count: 2))
            var sr = sampleRate.littleEndian
            data.append(Data(bytes: &sr, count: 4))
            var br = (sampleRate * UInt32(blockAlign)).littleEndian
            data.append(Data(bytes: &br, count: 4))
            var ba = UInt16(blockAlign).littleEndian
            data.append(Data(bytes: &ba, count: 2))
            var bps = UInt16(16).littleEndian
            data.append(Data(bytes: &bps, count: 2))
            data.append(Data("data".utf8))
            var ds = dataBytes.littleEndian
            data.append(Data(bytes: &ds, count: 4))

            var samples = [Int16](repeating: 0, count: totalFrames * channels)
            for frame in 0..<toneFrames {
                let phase = 2.0 * Double.pi * 440.0 * Double(frame) / Double(sampleRate)
                let val = Int16(max(-32767, min(32767, (sin(phase) * 0.45 * 32767.0).rounded()))).littleEndian
                let idx = (leadFrames + frame) * channels
                samples[idx] = val
                samples[idx + 1] = val
            }
            samples.withUnsafeBytes { data.append(contentsOf: $0) }
            try data.write(to: url)
            return url
        }

        let warmup = try makeToneWAV(in: dir, name: "chain_warmup_48k.wav", seconds: 30.0, channels: 2, sampleRate: 48_000, amplitude: 0.2)
        let track1_48k = try makeToneWAV(in: dir, name: "chain_1_48k.wav", seconds: 2.2, channels: 2, sampleRate: 48_000, amplitude: 0.4)
        let track2_441_padded = try makePaddedWAV(name: "chain_2_441_padded.wav", sampleRate: 44_100, leadSilence: 0.15, toneSeconds: 1.5, tailSilence: 0.25) // 1.9s
        let track3_48k_ultrashort = try makeToneWAV(in: dir, name: "chain_3_48k_short.wav", seconds: 0.38, channels: 2, sampleRate: 48_000, amplitude: 0.4)
        let track4_96k_padded = try makePaddedWAV(name: "chain_4_96k_padded.wav", sampleRate: 96_000, leadSilence: 0.12, toneSeconds: 1.1, tailSilence: 0.18) // 1.4s

        let advancedIDs = Mutex<[String]>([])
        let promotionOutgoingTimes = Mutex<[Double]>([])

        let result = try await Task { @PlaybackAudioActor () -> (Bool, Bool, [String], [Double], Double) in
            let backend = PlaybackAudioBackend()
            let lastOutgoingTime = Mutex<Double>(0)
            backend.bootstrap(
                onSnapshot: { snap in
                    if let elapsed = snap.elapsed, elapsed > 0.05 {
                        lastOutgoingTime.withLock { $0 = elapsed }
                    }
                },
                onAdvanced: { _, nextGen, snap in
                    let id = snap.advancedResource?.songID ?? "?"
                    advancedIDs.withLock { $0.append(id) }
                    promotionOutgoingTimes.withLock { $0.append(lastOutgoingTime.withLock { $0 }) }
                    lastOutgoingTime.withLock { $0 = 0 }
                    Task { @PlaybackAudioActor in
                        switch id {
                        case "t2-441":
                            backend.prepareNext(
                                resource: PlaybackResource(url: track3_48k_ultrashort, songID: "t3-short"),
                                generation: nextGen,
                                sequence: 20
                            )
                        case "t3-short":
                            backend.prepareNext(
                                resource: PlaybackResource(url: track4_96k_padded, songID: "t4-96k"),
                                generation: nextGen,
                                sequence: 21
                            )
                        default:
                            break
                        }
                    }
                },
                onFinished: { _, _ in }
            )
            defer { backend.shutdown() }

            // Pre-run the 48kHz manual render engine by ~24s on Bus 0 so recycled-bus non-48kHz clocks diverge by >2s.
            backend.load(resource: PlaybackResource(url: warmup, songID: "warmup"), next: nil, position: 0, generation: 1, sequence: 1)
            try await backend.player.waitUntilReady()
            try backend.graph.ensureEngineRunning()
            let renderBuf = AVAudioPCMBuffer(pcmFormat: backend.graph.engine.manualRenderingFormat, frameCapacity: 512)!
            backend.player.play()
            backend.graph.stopOutput()
            try backend.graph.withEngineLock {
                for _ in 0..<2250 {
                    _ = try backend.graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            // Load Track 1 (48kHz) + prepared Track 2 (44.1kHz padded) with transitions OFF.
            backend.load(
                resource: PlaybackResource(url: track1_48k, songID: "t1-48k"),
                next: PlaybackResource(url: track2_441_padded, songID: "t2-441"),
                position: 0,
                generation: 2,
                sequence: 2
            )
            backend.play(generation: 2, sequence: 3)
            try await backend.player.waitUntilReady()
            try await backend.incoming.waitUntilReady()

            // Wait for Track 1 to enter `.gaplessArmed` for incoming 44.1kHz Track 2.
            for _ in 0..<200 where !backend.transitionPhase.isGaplessArmed {
                try await Task.sleep(for: .milliseconds(15))
            }
            let armedBeforeInterruption = backend.transitionPhase.isGaplessArmed

            // Interruption 1: Seek backward while `.gaplessArmed` is active -> must cancel gapless and keep playing Track 1.
            backend.seek(to: 0.2, generation: 2, sequence: 4)
            try await backend.player.waitUntilReady()
            let disarmedOnSeek = !backend.transitionPhase.isGaplessArmed

            // Interruption 2: Rapid consecutive pause -> resume -> pause -> resume + toggle Crossfade ON -> OFF.
            backend.pause(generation: 2, sequence: 5)
            backend.play(generation: 2, sequence: 6)
            backend.setCrossfadeEnabled(true, sequence: 7)
            backend.setCrossfadeEnabled(false, sequence: 8)
            backend.pause(generation: 2, sequence: 9)
            backend.play(generation: 2, sequence: 10)
            try await backend.player.waitUntilReady()

            // Let Track 1 -> Track 2 (44.1kHz padded) -> Track 3 (0.38s ultra-short) -> Track 4 (96kHz padded) advance automatically.
            var maxClockRegression: Double = 0
            var previousItemID = backend.player.itemID
            var highWater: Double = 0
            for _ in 0..<450 where advancedIDs.withLock({ $0.count }) < 3 {
                let currentItemID = backend.player.itemID
                let cur = backend.player.currentPlaybackTime ?? 0
                if currentItemID != previousItemID {
                    previousItemID = currentItemID
                    highWater = cur
                } else {
                    maxClockRegression = max(maxClockRegression, highWater - cur)
                    highWater = max(highWater, cur)
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            // Observe Track 4 (96kHz) advancing cleanly after promotion without premature jump.
            let track4Initial = backend.player.currentPlaybackTime ?? -1
            try await Task.sleep(for: .milliseconds(220))
            let track4Later = backend.player.currentPlaybackTime ?? -1
            if backend.player.itemID == previousItemID, track4Initial >= 0, track4Later >= 0 {
                maxClockRegression = max(maxClockRegression, track4Initial - track4Later)
            }

            return (
                armedBeforeInterruption,
                disarmedOnSeek,
                advancedIDs.withLock { $0 },
                promotionOutgoingTimes.withLock { $0 },
                maxClockRegression
            )
        }.value

        XCTAssertTrue(result.0, "Track 1 must arm Gapless before mid-armed seek interruption")
        XCTAssertTrue(result.1, "Seeking during .gaplessArmed must cleanly disarm incoming 44.1kHz deck")
        XCTAssertEqual(result.2, ["t2-441", "t3-short", "t4-96k"],
                       "All 4 mixed-sample-rate tracks (including 44.1kHz padded, 0.38s ultra-short, and 96kHz padded) must advance in order")
        if result.3.count >= 2 {
            // Track 2 (1.9s 44.1kHz padded on recycled bus) must NOT finish 2s early before promoting Track 3!
            XCTAssertGreaterThan(result.3[1], 1.15,
                                 "44.1kHz padded Track 2 must play its full body + tail silence before advancing (observed \(result.3[1])s)")
        }
        XCTAssertLessThan(result.4, 0.08,
                          "Playback clock must advance monotonically across mixed-rate gapless transitions without backward jump (max regression \(result.4)s)")
    }

    func testAutoMixPreparedNon48kIncomingTracksKeepExactBeatStartAfterLongOutgoingPlay() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outgoing441 = try makeToneWAV(in: dir, name: "am_prep_out_441.wav", seconds: 40.0, channels: 2, sampleRate: 44_100, amplitude: 0.4)
        let incoming441 = try makeToneWAV(in: dir, name: "am_prep_in_441.wav", seconds: 10.0, channels: 2, sampleRate: 44_100, amplitude: 0.5)
        let incoming96k = try makeToneWAV(in: dir, name: "am_prep_in_96k.wav", seconds: 10.0, channels: 2, sampleRate: 96_000, amplitude: 0.5)

        // Subcase A: 44.1 kHz incoming track prepared at t = 0 while outgoing plays ~32s with AutoMix ON.
        // Must NOT stall in ~2.8s of dead silence when scheduled +0.5s ahead at AutoMix handoff.
        let subA = try await Task { @PlaybackAudioActor () -> (Float, Double, Float, Double) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let fileOut = try AVAudioFile(forReading: outgoing441)
            let fileIn = try AVAudioFile(forReading: incoming441)
            let nodeOut = try LocalFilePlaybackNode(file: fileOut, graph: graph, volume: 1, initialPosition: 0)
            let nodeIn = try LocalFilePlaybackNode(file: fileIn, graph: graph, volume: 1, initialPosition: 0.48)
            nodeOut.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<3000 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            nodeOut.volume = 0
            nodeOut.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            nodeIn.play(atHostTime: futureHostTime)
            graph.stopOutput()

            var beforePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            beforePeak = max(beforePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let beforeTime = nodeIn.engineTime ?? -1

            var afterPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            afterPeak = max(afterPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = nodeIn.engineTime ?? -1
            nodeIn.stopAndClean()
            nodeOut.stopAndClean()
            return (beforePeak, beforeTime, afterPeak, afterTime)
        }.value

        XCTAssertLessThan(subA.0, 0.02, "Prepared 44.1kHz AutoMix incoming track must stay silent before scheduled start")
        XCTAssertEqual(subA.1, 0.48, accuracy: 0.02, "Prepared 44.1kHz AutoMix incoming track must hold at 0.48s before start")
        XCTAssertGreaterThan(subA.2, 0.05,
                             "Prepared 44.1kHz AutoMix incoming track must output audio right after +0.5s instead of stalling in multi-second silence")
        XCTAssertEqual(subA.3, 0.64, accuracy: 0.08,
                       "Prepared 44.1kHz AutoMix incoming track clock must advance from 0.48s (observed \(subA.3)s)")

        // Subcase B: 96 kHz Hi-Res incoming track prepared at t = 0 while outgoing plays ~4s with AutoMix ON.
        // Must NOT start early during the +0.5s pre-beat arm window.
        let subB = try await Task { @PlaybackAudioActor () -> (Float, Double, Float, Double) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!

            let fileOut = try AVAudioFile(forReading: outgoing441)
            let fileIn96 = try AVAudioFile(forReading: incoming96k)
            let nodeOut = try LocalFilePlaybackNode(file: fileOut, graph: graph, volume: 1, initialPosition: 0)
            let nodeIn96 = try LocalFilePlaybackNode(file: fileIn96, graph: graph, volume: 1, initialPosition: 0.48)
            nodeOut.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<380 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            nodeOut.volume = 0
            nodeOut.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            nodeIn96.play(atHostTime: futureHostTime)
            graph.stopOutput()

            var beforePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            beforePeak = max(beforePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let beforeTime = nodeIn96.engineTime ?? -1

            var afterPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            afterPeak = max(afterPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = nodeIn96.engineTime ?? -1
            nodeIn96.stopAndClean()
            nodeOut.stopAndClean()
            return (beforePeak, beforeTime, afterPeak, afterTime)
        }.value

        XCTAssertLessThan(subB.0, 0.02,
                          "Prepared 96kHz AutoMix incoming track must NOT jump in early before its scheduled beat start")
        XCTAssertEqual(subB.1, 0.48, accuracy: 0.02, "Prepared 96kHz AutoMix incoming track must hold at 0.48s before start")
        XCTAssertGreaterThan(subB.2, 0.05, "Prepared 96kHz AutoMix incoming track must output audio after scheduled start")
        XCTAssertEqual(subB.3, 0.64, accuracy: 0.08,
                       "Prepared 96kHz AutoMix incoming track clock must advance from 0.48s (observed \(subB.3)s)")

        // Subcase C: Recycled AutoMix slot + tempo-stretched incoming start (pitch.rate = 0.86 / 1.14) AND
        // staged AutoMix file (44.1 kHz on slot.inlet Bus 1 alongside 48 kHz sourceNode on Bus 0) after 32s playback.
        let subC = try await Task { @PlaybackAudioActor () -> (Float, Double, Float, Double) in
            let graph = SharedAudioGraph()
            graph.autoMixEnabled = true
            defer { graph.stop() }
            let renderBuf = AVAudioPCMBuffer(pcmFormat: graph.engine.manualRenderingFormat, frameCapacity: 512)!
            let plan = AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 28,
                incomingStartTime: 0.48,
                duration: 8,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: 0.86,
                outgoingEndGainScale: 1,
                incomingStartGainScale: 1,
                styleID: .crossfade,
                inStartDelay: 0,
                beatSeconds: 0.5,
                echoDelaySeconds: 0.375
            )

            // Track 1 plays on Slot 0 with tempo stretch, then releases Slot 0.
            let file1 = try AVAudioFile(forReading: outgoing441)
            let node1 = try LocalFilePlaybackNode(file: file1, graph: graph, volume: 1, initialPosition: 0)
            node1.effects?.prepareForTransition(plan, deck: .incoming)
            node1.effects?.apply(plan, deck: .incoming, progress: 0.3)
            node1.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<1500 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            node1.stopAndClean()

            // Track 2 plays on Slot 1 while Slot 0 hosts a 48kHz sourceNode (online stream) + staged 44.1kHz LocalFilePlaybackNode!
            let file2 = try AVAudioFile(forReading: outgoing441)
            let node2 = try LocalFilePlaybackNode(file: file2, graph: graph, volume: 1, initialPosition: 0)
            let format48 = graph.engine.manualRenderingFormat
            let dummySource = AVAudioSourceNode(format: format48) { _, _, frameCount, outputData in
                let abl = UnsafeMutableAudioBufferListPointer(outputData)
                for idx in 0..<abl.count {
                    if let ptr = abl[idx].mData { memset(ptr, 0, Int(abl[idx].mDataByteSize)) }
                }
                _ = frameCount
                return noErr
            }
            let sharedEffects = try XCTUnwrap(try graph.attachPlaybackNode(dummySource, format: format48, volume: 1))
            let fileStaged = try AVAudioFile(forReading: incoming441)
            let stagedNode = try LocalFilePlaybackNode(file: fileStaged, graph: graph, volume: 1, initialPosition: 0.48, sharedEffects: sharedEffects)

            node2.play()
            graph.stopOutput()
            try graph.withEngineLock {
                for _ in 0..<2000 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }
            node2.volume = 0
            node2.pause()
            try graph.withEngineLock {
                for _ in 0..<12 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                }
            }

            try graph.startOutputIfNeeded(didStartEngine: false)
            for _ in 0..<80 {
                if graph.hostTime(forEngineSampleTime: graph.withEngineLock { graph.engine.manualRenderingSampleTime }) != nil {
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }

            // Replicate updateAutoMix arming sequence: prepareForTransition -> apply(progress: 0) -> play(atHostTime:)
            sharedEffects.prepareForTransition(plan, deck: .incoming)
            sharedEffects.apply(plan, deck: .incoming, progress: 0.5) // non-zero gain mid-ramp so audible PCM can pass
            let currentSample = graph.withEngineLock { graph.engine.manualRenderingSampleTime }
            let futureHostTime = try XCTUnwrap(graph.hostTime(forEngineSampleTime: currentSample + 24_000)) // +0.5s
            stagedNode.play(atHostTime: futureHostTime)
            graph.stopOutput()

            var beforePeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<10 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            beforePeak = max(beforePeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let beforeTime = stagedNode.engineTime ?? -1

            var afterPeak: Float = 0
            try graph.withEngineLock {
                for _ in 0..<52 {
                    _ = try graph.engine.renderOffline(512, to: renderBuf)
                    if let ch0 = renderBuf.floatChannelData?[0] {
                        for i in 0..<Int(renderBuf.frameLength) {
                            afterPeak = max(afterPeak, abs(ch0[i]))
                        }
                    }
                }
            }
            let afterTime = stagedNode.engineTime ?? -1
            stagedNode.stopAndClean()
            graph.detach(dummySource)
            graph.releaseAutoMix(dummySource)
            node2.stopAndClean()
            return (beforePeak, beforeTime, afterPeak, afterTime)
        }.value

        XCTAssertLessThan(subC.0, 0.02, "Staged 44.1kHz AutoMix node alongside 48kHz sourceNode must stay silent before start")
        XCTAssertEqual(subC.1, 0.48, accuracy: 0.02, "Staged 44.1kHz AutoMix node must hold at 0.48s before start")
        XCTAssertGreaterThan(subC.2, 0.03,
                             "Staged 44.1kHz AutoMix node alongside 48kHz sourceNode must output audio right after +0.5s")
        XCTAssertEqual(subC.3, 0.62, accuracy: 0.09,
                       "Staged 44.1kHz AutoMix node clock must advance cleanly at stretched rate (observed \(subC.3)s)")
    }

    func testUnpreparedTrackCompletionPlaysFullAudibleTailBeforeFiringOnFinished() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song1 = try makeToneWAV(in: dir, name: "tail_cutoff_1.wav", seconds: 1.40, channels: 2, sampleRate: 44_100, amplitude: 0.45)
        let song2 = try makeToneWAV(in: dir, name: "tail_cutoff_2.wav", seconds: 1.00, channels: 2, sampleRate: 48_000, amplitude: 0.35)

        // Part A: Local/cached file without preloaded `next` (e.g. Autoplay continuation or weak-network online next)
        // immediately loads `song2` inside `onFinished`. Must NOT chop off the last ~0.55s of `song1` or jump +550ms!
        do {
            let backend = PlaybackAudioBackend()
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }

            var confirmedAt: TimeInterval?
            var finishedAt: TimeInterval?
            var loadedFollowUp = false
            engine.onStateChange = {
                if confirmedAt == nil, engine.isPlaybackConfirmed {
                    confirmedAt = ProcessInfo.processInfo.systemUptime
                }
            }
            engine.onFinished = {
                finishedAt = ProcessInfo.processInfo.systemUptime
                // Mirrors NowPlayingModel.onFinished immediately loading an unprepared next song (flushing spatial output).
                engine.load(url: song2, autoplay: true)
                loadedFollowUp = true
            }

            engine.load(url: song1, autoplay: true)
            for _ in 0..<250 where !loadedFollowUp {
                if confirmedAt == nil, engine.isPlaybackConfirmed {
                    confirmedAt = ProcessInfo.processInfo.systemUptime
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            XCTAssertTrue(loadedFollowUp, "Outgoing local song must complete and trigger follow-up load")
            let audibleSpan = (finishedAt ?? 0) - (confirmedAt ?? 0)
            XCTAssertGreaterThanOrEqual(audibleSpan, 1.28,
                                        "Local 1.40s song must audibly play its full tail before onFinished flushes output (only played \(audibleSpan)s, chopping \(1.40 - audibleSpan)s)")
        }

        // Part B: Online HTTP stream (`FFmpegStreamPlayer`) without preloaded `next` must also play its full audible tail.
        do {
            let (server, base) = try await serveAudio(song1)
            defer { server.cancel() }
            let streamURL = base.appendingPathComponent("tail_stream_1.wav")

            let backend = PlaybackAudioBackend()
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }

            var confirmedAt: TimeInterval?
            var finishedAt: TimeInterval?
            var loadedFollowUp = false
            engine.onStateChange = {
                if confirmedAt == nil, engine.isPlaybackConfirmed {
                    confirmedAt = ProcessInfo.processInfo.systemUptime
                }
            }
            engine.onFinished = {
                finishedAt = ProcessInfo.processInfo.systemUptime
                engine.load(url: song2, autoplay: true)
                loadedFollowUp = true
            }

            engine.load(url: streamURL, autoplay: true)
            for _ in 0..<300 where !loadedFollowUp {
                if confirmedAt == nil, engine.isPlaybackConfirmed {
                    confirmedAt = ProcessInfo.processInfo.systemUptime
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            XCTAssertTrue(loadedFollowUp, "Outgoing HTTP stream must complete and trigger follow-up load")
            let audibleSpan = (finishedAt ?? 0) - (confirmedAt ?? 0)
            XCTAssertGreaterThanOrEqual(audibleSpan, 1.28,
                                        "Streamed 1.40s song must audibly play its full tail before onFinished flushes output (only played \(audibleSpan)s, chopping \(1.40 - audibleSpan)s)")
        }

        // Part C: Mid-tail-drain pause and seek backward (after render head hit EOF, while final ~0.4s is still audible)
        // must cancel premature completion, preserve audible pause position (< 1.35s), and finish only after seeked replay.
        do {
            let backend = PlaybackAudioBackend()
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }

            var finishEvents = 0
            engine.onFinished = { finishEvents += 1 }
            engine.load(url: song1, autoplay: true)

            // Wait until render head reaches 1.40s EOF while audible time is still ~0.85..1.15s (inside tail drain).
            var enteredTailDrain = false
            for _ in 0..<200 {
                let state = await Task { @PlaybackAudioActor () -> (Double, Double) in
                    (backend.player.enginePlaybackTime ?? 0, backend.player.currentPlaybackTime ?? 0)
                }.value
                if state.0 >= 1.39, state.1 > 0.5, state.1 < 1.25 {
                    enteredTailDrain = true
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(enteredTailDrain, "Expected track to enter audible tail drain window before end")

            engine.pause()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(finishEvents, 0, "Pausing inside audible tail drain must cancel completion callback")
            XCTAssertLessThan(engine.elapsed, 1.35, "Pausing inside audible tail drain must hold audible position rather than snapping to EOF")

            engine.seek(to: 0.90)
            engine.play()
            for _ in 0..<150 where finishEvents == 0 {
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertEqual(finishEvents, 1, "Resuming after seek out of tail drain must complete cleanly once")
        }
    }
}
