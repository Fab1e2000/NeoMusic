import AVFoundation
import Foundation
import FrontAMPages
import MediaPlayer
import UIKit
import XCTest
@testable import NeoMusic

final class AutoMixEnhancementsTests: XCTestCase {
    private func makeSongAnalysis(
        duration: TimeInterval = 120,
        bpm: Double = 120,
        confidence: Double = 0.85,
        loudnessDB: Float = -14,
        leadingSilence: TimeInterval = 0,
        trailingSilence: TimeInterval = 0,
        key: AutoMixMusicalKey? = nil
    ) -> AnalyzedSong {
        let framesPerSecond = 50
        let frameCount = Int(duration * Double(framesPerSecond))
        let leadingFrames = Int(leadingSilence * Double(framesPerSecond))
        let trailingStart = max(0, frameCount - Int(trailingSilence * Double(framesPerSecond)))

        var energy = [Float](repeating: 0.7, count: frameCount)
        var loudness = [Float](repeating: loudnessDB, count: frameCount)
        for i in 0..<frameCount {
            if i < leadingFrames || i >= trailingStart {
                energy[i] = 0
                loudness[i] = -120
            }
        }

        let beatInterval = 60.0 / bpm
        var beats: [TimeInterval] = []
        var downbeats: [TimeInterval] = []
        var t = max(leadingSilence, 0.5)
        var idx = 0
        while t < duration - trailingSilence {
            beats.append(t)
            if idx % 4 == 0 { downbeats.append(t) }
            t += beatInterval
            idx += 1
        }

        let track = AutoMixTrackAnalysis(
            bpm: bpm,
            confidence: confidence,
            beats: beats,
            downbeats: downbeats,
            regionStart: 0,
            normalizedEnergy: energy,
            loudnessDecibels: loudness,
            lowFrequencyRatios: [Float](repeating: 0.35, count: frameCount),
            midFrequencyRatios: [Float](repeating: 0.40, count: frameCount),
            highFrequencyRatios: [Float](repeating: 0.25, count: frameCount),
            spectralNovelty: [Float](repeating: 0.2, count: frameCount),
            modelBeatActivations: [Float](repeating: 0.8, count: frameCount),
            modelDownbeatActivations: [Float](repeating: 0.8, count: frameCount),
            musicalKey: key
        )
        return AnalyzedSong(duration: duration, track: track)
    }

    func testMusicalKeyEstimationAndCamelotDistance() throws {
        // Strong C major profile (C, D, E, F, G, A, B with C/E/G emphasis)
        let cMajorChroma: [Double] = [10, 0.2, 4, 0.2, 7, 5, 0.2, 8, 0.2, 4, 0.2, 3]
        let cMajor = try XCTUnwrap(AutoMixMusicalKey.estimate(from: cMajorChroma))
        XCTAssertEqual(cMajor.pitchClass, 0)
        XCTAssertTrue(cMajor.isMajor)
        XCTAssertEqual(cMajor.camelotNumber, 8)
        XCTAssertGreaterThan(cMajor.confidence, 0.7)

        // Strong A minor profile (A=9, B=11, C=0, D=2, E=4, F=5, G=7)
        let aMinorChroma: [Double] = [7, 0.2, 4, 0.2, 8, 4, 0.2, 4, 0.2, 10, 0.2, 3]
        let aMinor = try XCTUnwrap(AutoMixMusicalKey.estimate(from: aMinorChroma))
        XCTAssertEqual(aMinor.pitchClass, 9)
        XCTAssertFalse(aMinor.isMajor)
        XCTAssertEqual(aMinor.camelotNumber, 8)

        let gMajor = AutoMixMusicalKey(pitchClass: 7, isMajor: true, confidence: 0.8)
        let cSharpMajor = AutoMixMusicalKey(pitchClass: 1, isMajor: true, confidence: 0.8)
        let fSharpMajor = AutoMixMusicalKey(pitchClass: 6, isMajor: true, confidence: 0.8)
        let weakKey = AutoMixMusicalKey(pitchClass: 6, isMajor: true, confidence: 0.4)

        XCTAssertEqual(cMajor.camelotDistance(to: cMajor), 0)
        XCTAssertEqual(cMajor.camelotDistance(to: aMinor), 1)
        XCTAssertEqual(cMajor.camelotDistance(to: gMajor), 1)
        XCTAssertEqual(cMajor.camelotDistance(to: cSharpMajor), 5)
        XCTAssertEqual(cMajor.camelotDistance(to: fSharpMajor), 6)

        XCTAssertEqual(AutoMixTransitionPlanner.harmonicTargetBeats(outgoing: cMajor, incoming: gMajor), 32)
        XCTAssertEqual(AutoMixTransitionPlanner.harmonicTargetBeats(outgoing: cMajor, incoming: aMinor), 32)
        XCTAssertEqual(AutoMixTransitionPlanner.harmonicTargetBeats(outgoing: cMajor, incoming: fSharpMajor), 8)
        XCTAssertEqual(AutoMixTransitionPlanner.harmonicTargetBeats(outgoing: cMajor, incoming: weakKey), 32)
    }

    func testHarmonicClashShortensSmartTransitionDuration() throws {
        let cMajor = AutoMixMusicalKey(pitchClass: 0, isMajor: true, confidence: 0.85)
        let fSharpMajor = AutoMixMusicalKey(pitchClass: 6, isMajor: true, confidence: 0.85)

        let outgoing = makeSongAnalysis(key: cMajor)
        let compatibleIncoming = makeSongAnalysis(key: cMajor)
        let clashingIncoming = makeSongAnalysis(key: fSharpMajor)

        let compatiblePlan = try AutoMixTransitionPlanner.plan(from: outgoing, to: compatibleIncoming, threshold: .standard)
        let clashingPlan = try AutoMixTransitionPlanner.plan(from: outgoing, to: clashingIncoming, threshold: .standard)

        XCTAssertEqual(compatiblePlan.kind, .smart)
        XCTAssertEqual(clashingPlan.kind, .smart)
        XCTAssertTrue([.bassSwap, .filterSweep, .earlyHandover].contains(compatiblePlan.styleID))
        XCTAssertTrue([.quickSwap, .beatEchoOut].contains(clashingPlan.styleID))
        XCTAssertLessThan(clashingPlan.duration, compatiblePlan.duration)
    }

    func testFallbackCrossfadeTrimsDeadLeadingAndTrailingSilence() throws {
        let outgoing = makeSongAnalysis(duration: 60, confidence: 0.1, trailingSilence: 10)
        let incoming = makeSongAnalysis(duration: 60, confidence: 0.1, leadingSilence: 6)

        let plan = try AutoMixTransitionPlanner.plan(from: outgoing, to: incoming, threshold: .standard)
        XCTAssertEqual(plan.kind, .fallback)
        // Outgoing audible audio ends at 50s (+0.15s tail margin), not 60s.
        XCTAssertEqual(plan.outgoingStartTime + plan.duration, 50.15, accuracy: 0.35)
        // Incoming audible audio begins at 6s (-0.1s breath room), not 0s.
        XCTAssertEqual(plan.incomingStartTime, 5.9, accuracy: 0.35)
    }

    func testBitChordStrategyCoversAllCoreBranches() throws {
        let cMajor = AutoMixMusicalKey(pitchClass: 0, isMajor: true, confidence: 0.85)
        let baseA = makeSongAnalysis(duration: 180, bpm: 120, confidence: 0.90, key: cMajor)
        let baseB = makeSongAnalysis(duration: 180, bpm: 120, confidence: 0.90, key: cMajor)

        // 1. Groove (same tempo, keys & vocals clear)
        let groovePlan = try AutoMixTransitionPlanner.plan(from: baseA, to: baseB, threshold: .standard, outgoingID: "a", incomingID: "b")
        XCTAssertEqual(groovePlan.kind, .smart)
        XCTAssertTrue([.bassSwap, .filterSweep, .earlyHandover].contains(groovePlan.styleID))

        // 2. Vocal clash on same tempo -> beatEchoOut or quickSwap with echo delay
        var sungTrackA = baseA.track
        var sungTrackB = baseB.track
        sungTrackA.vocalWindows = [AutoMixCurveWindow(startTime: 100, frameRate: 10, values: [Float](repeating: 0.8, count: 800))]
        sungTrackB.vocalWindows = [AutoMixCurveWindow(startTime: 0, frameRate: 10, values: [Float](repeating: 0.8, count: 800))]
        let vocalClashPlan = try AutoMixTransitionPlanner.plan(
            from: AnalyzedSong(duration: 180, track: sungTrackA),
            to: AnalyzedSong(duration: 180, track: sungTrackB),
            threshold: .standard, outgoingID: "va", incomingID: "vb"
        )
        XCTAssertEqual(vocalClashPlan.styleID, .beatEchoOut)
        XCTAssertGreaterThan(vocalClashPlan.echoDelaySeconds, 0.2)
        XCTAssertLessThanOrEqual(vocalClashPlan.echoDelaySeconds, 0.6)

        // 3. Tempo mismatch -> phrase style (filterHandover or echoOut) without stretching
        let fastB = makeSongAnalysis(duration: 180, bpm: 165, confidence: 0.90, key: cMajor)
        let mismatchPlan = try AutoMixTransitionPlanner.plan(from: baseA, to: fastB, threshold: .standard, outgoingID: "ma", incomingID: "mb")
        XCTAssertTrue([.filterHandover, .echoOut].contains(mismatchPlan.styleID))
        XCTAssertEqual(mismatchPlan.incomingStartPlaybackRate, 1.0, accuracy: 0.001)

        // 4. Soft/loose pulse -> softLanding
        let softB = makeSongAnalysis(duration: 180, bpm: 120, confidence: 0.45, key: cMajor)
        let softPlan = try AutoMixTransitionPlanner.plan(from: baseA, to: softB, threshold: .standard, outgoingID: "sa", incomingID: "sb")
        XCTAssertEqual(softPlan.styleID, .softLanding)
    }

    @PlaybackAudioActor
    func testBitChordAutoMixEffectsApplyAllStylesAndResetCleanly() async throws {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
        let source = AVAudioPlayerNode()
        engine.attach(source)
        let effects = try AutoMixEffects(engine: engine, source: source, format: format, destination: engine.mainMixerNode)
        defer {
            effects.teardown(from: engine)
            if source.engine === engine { engine.detach(source) }
        }

        effects.deckVolume = 1.0
        for styleID in AutoMixStyleID.allCases {
            let style = AutoMixStyles.style(styleID)
            let plan = AutoMixTransitionPlan(
                kind: styleID == .crossfade ? .fallback : .smart,
                outgoingStartTime: 120,
                incomingStartTime: 4,
                duration: 8,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: style.beatMatched ? 1.04 : 1.0,
                styleID: styleID,
                inStartDelay: style.inStartsAt * 8,
                beatSeconds: 0.5,
                echoDelaySeconds: style.echoes ? 0.5 : 0
            )
            effects.prepareForTransition(plan, deck: .outgoing)
            for step in stride(from: 0.0, through: 1.0, by: 0.25) {
                effects.apply(plan, deck: .outgoing, progress: step)
                XCTAssertTrue(effects.effectiveAudibleGain.isFinite)
            }
            effects.prepareForTransition(plan, deck: .incoming)
            for step in stride(from: 0.0, through: 1.0, by: 0.25) {
                effects.apply(plan, deck: .incoming, progress: step)
                XCTAssertTrue(effects.effectiveAudibleGain.isFinite)
            }
            effects.reset()
            XCTAssertEqual(effects.playbackRate, 1.0, accuracy: 0.001)
            XCTAssertEqual(effects.effectiveAudibleGain, 1.0, accuracy: 0.001)
        }
        effects.silence()
        XCTAssertEqual(effects.effectiveAudibleGain, 0.0, accuracy: 0.001)
    }

    func testBitChordAnalysisCacheRoundTripsExtendedFields() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bitchord-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dummyAudio = dir.appendingPathComponent("song.wav")
        try Data(repeating: 0, count: 128).write(to: dummyAudio)

        var base = makeSongAnalysis(duration: 180, bpm: 124, confidence: 0.92).track
        base.headBeats = AutoMixBeatSide(beats: [0.5, 1.0], downbeats: [0.5], bpm: 124.2, confidence: 0.94)
        base.tailBeats = AutoMixBeatSide(beats: [170.0, 170.5], downbeats: [170.0], bpm: 124.0, confidence: 0.91)
        base.vocalWindows = [AutoMixCurveWindow(startTime: 0, frameRate: 43.066, values: [0.1, 0.8, 0.9])]
        base.levelWindows = [AutoMixCurveWindow(startTime: 0, frameRate: 10, values: [0.0, 0.7, 0.8])]
        base.energyCurve = [AutoMixEnergySample(time: 1.0, energy: 0.42)]
        base.introEndTime = 12.5
        base.outroStartTime = 164.0
        let expected = AnalyzedSong(duration: 180, track: base)

        let cacheDir = dir.appendingPathComponent("cache")
        let writerCache = AutoMixAnalysisCache(directory: cacheDir, analyze: { _ in expected })
        _ = try await writerCache.song(id: "track-1", url: dummyAudio)

        let readerCache = AutoMixAnalysisCache(directory: cacheDir, analyze: { _ in
            XCTFail("Expected disk cache hit, not re-analysis")
            return expected
        })
        let reloaded = try await readerCache.song(id: "track-1", url: dummyAudio)
        XCTAssertEqual(reloaded.track.headBeats, base.headBeats)
        XCTAssertEqual(reloaded.track.tailBeats, base.tailBeats)
        XCTAssertEqual(reloaded.track.vocalWindows, base.vocalWindows)
        XCTAssertEqual(reloaded.track.levelWindows, base.levelWindows)
        XCTAssertEqual(reloaded.track.introEndTime, 12.5, accuracy: 0.001)
        XCTAssertEqual(reloaded.track.outroStartTime, 164.0, accuracy: 0.001)
    }

    @MainActor
    func testDisablingSongTransitionNeverPlansOrRunsAutoMix() async throws {
        actor PlanCounter {
            var count = 0
            func record() { count += 1 }
        }
        let counter = PlanCounter()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audioA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 6)
        let audioB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 6)

        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            await counter.record()
            return AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 2,
                incomingStartTime: 0,
                duration: 3,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1,
                styleID: .filterSweep
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        // Transition disabled: neither AutoMix nor crossfade should ever plan or overlap.
        engine.autoMixEnabled = false
        engine.crossfadeEnabled = false
        engine.load(
            url: audioA, nextURL: audioB,
            songID: "off-a", nextSongID: "off-b",
            entryID: UUID(), nextEntryID: UUID(),
            autoplay: true
        )
        try await Task.sleep(for: .milliseconds(350))
        let countWhileOff = await counter.count
        XCTAssertEqual(countWhileOff, 0, "AutoMix planner must never run when song transition is OFF")
        XCTAssertFalse(engine.isCrossfading)
        XCTAssertNil(engine.autoMixStatus)

        // Enable AutoMix, let a plan be created, then immediately turn AutoMix OFF -> plan must be discarded and never execute.
        engine.autoMixEnabled = true
        for _ in 0..<100 {
            if await counter.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let countAfterEnable = await counter.count
        XCTAssertEqual(countAfterEnable, 1)

        engine.autoMixEnabled = false
        try await Task.sleep(for: .milliseconds(250))
        let residualState = await Task { @PlaybackAudioActor in
            (backend.transition != nil, backend.mixStartHostTime != nil, backend.crossfadeEnabled, backend.graph.autoMixEnabled)
        }.value
        XCTAssertFalse(residualState.0, "Turning AutoMix OFF must discard any planned transition")
        XCTAssertFalse(residualState.1, "Turning AutoMix OFF must clear any armed mixStartHostTime")
        XCTAssertFalse(residualState.2, "Crossfade must remain OFF when song transition is disabled")
        XCTAssertFalse(residualState.3)

        // Also verify full NowPlayingModel toggle OFF -> natural advance between two local songs never crossfades or runs AutoMix.
        let model = NowPlayingModel(
            queue: [
                LibrarySongItem(id: "loc-a", title: "A", artist: "Artist", album: "Album A", albumArtist: "Artist", trackNumber: 1, artwork: .missing),
                LibrarySongItem(id: "loc-b", title: "B", artist: "Artist", album: "Album B", albumArtist: "Artist", trackNumber: 1, artwork: .missing),
            ],
            currentIndex: 0,
            isPlaying: true
        )
        let savedEnabled = model.isSongTransitionEnabled
        defer {
            model.isSongTransitionEnabled = savedEnabled
            model.shutdownPlayback()
        }
        model.repeatMode = .off
        model.isSongTransitionEnabled = false
        let shortA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("short-a.wav"), seconds: 2)
        let shortB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("short-b.wav"), seconds: 3)
        model.configurePlayback(
            resolveURL: { $0 == "loc-a" ? shortA : ($0 == "loc-b" ? shortB : nil) },
            persistenceURL: root.appendingPathComponent("off-queue.json")
        )
        model.startCurrent()
        for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(model.isAutoMixEnabled)
        XCTAssertFalse(model.isConservativeCrossfadeEnabled)
        XCTAssertEqual(model.audio?.autoMixEnabled, false)
        XCTAssertEqual(model.audio?.crossfadeEnabled, false)

        // Let Track A naturally advance to Track B; verify crossfade/AutoMix never activates.
        var sawCrossfadeOrAutoMix = false
        for _ in 0..<200 where model.current.id != "loc-b" {
            if model.audio?.isCrossfading == true || model.audio?.autoMixHandoff != nil || model.autoMixStatus != nil {
                sawCrossfadeOrAutoMix = true
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.current.id, "loc-b")
        XCTAssertFalse(sawCrossfadeOrAutoMix, "When song transition is OFF, local songs must never crossfade or run AutoMix")
        await model.flushQueuePersistence()
    }

    func testRelativeLoudnessAlignmentAttenuatesLouderTrackWithoutClipping() {
        let quiet = makeSongAnalysis(loudnessDB: -20)
        let loud = makeSongAnalysis(loudnessDB: -10)
        let similar = makeSongAnalysis(loudnessDB: -19.6)

        let quietToLoud = AutoMixTransitionPlanner.loudnessAlignmentScales(
            outgoing: quiet.track, outgoingStart: 90, incoming: loud.track, incomingStart: 5, duration: 10
        )
        XCTAssertEqual(quietToLoud.outgoingEnd, 1.0, accuracy: 0.001)
        XCTAssertLessThan(quietToLoud.incomingStart, 0.55)
        XCTAssertGreaterThanOrEqual(quietToLoud.incomingStart, 0.49)

        let loudToQuiet = AutoMixTransitionPlanner.loudnessAlignmentScales(
            outgoing: loud.track, outgoingStart: 90, incoming: quiet.track, incomingStart: 5, duration: 10
        )
        XCTAssertEqual(loudToQuiet.incomingStart, 1.0, accuracy: 0.001)
        XCTAssertLessThan(loudToQuiet.outgoingEnd, 0.55)
        XCTAssertGreaterThanOrEqual(loudToQuiet.outgoingEnd, 0.49)

        let matched = AutoMixTransitionPlanner.loudnessAlignmentScales(
            outgoing: quiet.track, outgoingStart: 90, incoming: similar.track, incomingStart: 5, duration: 10
        )
        XCTAssertEqual(matched.outgoingEnd, 1.0, accuracy: 0.001)
        XCTAssertEqual(matched.incomingStart, 1.0, accuracy: 0.001)
    }

    @MainActor
    func testConsecutiveAlbumPairStrictAdjacencyRules() {
        func onlineSong(id: String, album: String = "Test Album", albumID: Int64? = 1001, disc: Int = 1, track: Int) -> LibrarySongItem {
            LibrarySongItem(
                id: id, title: "Song \(track)", artist: "Artist", album: album, albumArtist: "Artist",
                trackNumber: track, artwork: .missing, discNumber: disc, onlineAlbumID: albumID
            )
        }

        func localSong(id: String, album: String = "Local Album", dir: String = "Music/LocalAlbum", disc: Int = 1, track: Int) -> LibrarySongItem {
            LibrarySongItem(
                id: id, title: "Local \(track)", artist: "Artist", album: album, albumArtist: "Artist",
                trackNumber: track, artwork: .missing, albumDirectory: dir, discNumber: disc
            )
        }

        let t2 = onlineSong(id: "netease:1:2", track: 2)
        let t3 = onlineSong(id: "netease:1:3", track: 3)
        let t4 = onlineSong(id: "netease:1:4", track: 4)
        let disc2T3 = onlineSong(id: "netease:1:13", disc: 2, track: 3)
        let otherAlbumT3 = onlineSong(id: "netease:1:23", albumID: 2002, track: 3)
        let missingTrack0 = onlineSong(id: "netease:1:30", track: 0)
        let missingTrack1 = onlineSong(id: "netease:1:31", track: 1)
        let placeholderA = onlineSong(id: "netease:1:40", album: "——", albumID: 1001, track: 1)
        let placeholderB = onlineSong(id: "netease:1:41", album: "——", albumID: 1001, track: 2)

        XCTAssertTrue(NowPlayingModel.isConsecutiveAlbumPair(t2, t3))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(t2, t4))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(t3, t2))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(t2, t2))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(t2, disc2T3))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(t2, otherAlbumT3))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(missingTrack0, missingTrack1))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(placeholderA, placeholderB))

        let local1 = localSong(id: "local:1", track: 1)
        let local2 = localSong(id: "local:2", track: 2)
        let localOtherDir2 = localSong(id: "local:3", dir: "Music/OtherAlbum", track: 2)
        XCTAssertTrue(NowPlayingModel.isConsecutiveAlbumPair(local1, local2))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(local1, localOtherDir2))
        XCTAssertFalse(NowPlayingModel.isConsecutiveAlbumPair(local1, t2))
    }

    func testStreamRenderGateDelayedSlicePreservesExactPrefixSilenceAndPayload() {
        let totalFrames = 16
        let skipFrames = 6
        let renderFrames = totalFrames - skipFrames
        let bytesPerFrame = 8 // stereo interleaved Float32
        let byteCount = totalFrames * bytesPerFrame
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<Float>.alignment)
        defer { raw.deallocate() }
        memset(raw, 0, byteCount)

        var list = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(byteCount), mData: raw)
        )
        let status = StreamRenderGate.renderDelayedSlice(
            into: &list,
            frameCount: AVAudioFrameCount(renderFrames),
            skipping: AVAudioFrameCount(skipFrames),
            bytesPerFrame: bytesPerFrame
        ) { count, output in
            let floats = output.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
            for i in 0..<Int(count) {
                let value = Float(i + 1)
                floats[i * 2] = value
                floats[i * 2 + 1] = -value
            }
            return noErr
        }

        XCTAssertEqual(status, noErr)
        let out = raw.assumingMemoryBound(to: Float.self)
        for i in 0..<skipFrames {
            XCTAssertEqual(out[i * 2], 0)
            XCTAssertEqual(out[i * 2 + 1], 0)
        }
        for i in 0..<renderFrames {
            let idx = skipFrames + i
            XCTAssertEqual(out[idx * 2], Float(i + 1))
            XCTAssertEqual(out[idx * 2 + 1], -Float(i + 1))
        }
    }

    func testAutoMixHostTimeAnchoringForLocalAndOnlineStreams() throws {
        let anchor: UInt64 = 10_000_000_000
        let elapsed: Double = 194.6
        let targetTime: Double = 195.0
        let localDuration: Double = 200.0

        let localEnd = anchor &+ AVAudioTime.hostTime(forSeconds: localDuration - elapsed)
        let localStart = try XCTUnwrap(
            StreamingPlaybackDeck.hostTime(
                forPlaybackTime: targetTime,
                localEndHostTime: localEnd,
                localDuration: localDuration
            )
        )
        let expectedStart = anchor &+ AVAudioTime.hostTime(forSeconds: targetTime - elapsed)
        XCTAssertEqual(
            AVAudioTime.seconds(forHostTime: localStart),
            AVAudioTime.seconds(forHostTime: expectedStart),
            accuracy: 0.0005
        )

        let streamStart = try XCTUnwrap(
            StreamingPlaybackDeck.hostTime(
                forPlaybackTime: targetTime,
                streamElapsed: elapsed,
                anchorHostTime: anchor
            )
        )
        XCTAssertEqual(streamStart, expectedStart)
        XCTAssertNil(
            StreamingPlaybackDeck.hostTime(
                forPlaybackTime: elapsed,
                streamElapsed: elapsed,
                anchorHostTime: anchor
            )
        )
    }

    @MainActor
    func testNeteaseAutoMixAnalysisCacheVersionMatchesBitChordV1() {
        XCTAssertEqual(NeteaseAutoMixFiles.analysisDirectoryName, "BitChord-BeatThis-v1")
    }

    @MainActor
    func testLongAudioSkipsAutoMixOnEitherDeckAndResumesForNormalSongs() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let short = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("short.wav"), seconds: 5)
        let long = root.appendingPathComponent("long.wav")
        try PlayerTestFixtures.writeLongAudio(at: long)
        XCTAssertThrowsError(try AutoMixPCMReader.readFullMono(url: long)) { error in
            XCTAssertEqual(error as? AutoMixAnalysisError, .trackTooLong)
        }
        XCTAssertEqual(try AutoMixPCMReader.readFullMono(url: short).duration, 5, accuracy: 0.01)

        let backend = PlaybackAudioBackend { _, current, _, next, _ in
            XCTAssertEqual(current, short)
            XCTAssertEqual(next, short)
            return .init(kind: .fallback, outgoingStartTime: 3, incomingStartTime: 0, duration: 2,
                         outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true
        for (first, second, expected) in [(long, short, "长音频"), (short, short, "交叉淡化"),
                                          (short, long, "长音频"), (short, short, "交叉淡化")] {
            engine.load(url: first, nextURL: second, songID: "first", nextSongID: "second")
            for _ in 0..<100 where engine.autoMixStatus?.contains(expected) != true {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(engine.autoMixStatus?.contains(expected) == true, engine.autoMixStatus ?? "nil")
            XCTAssertNil(engine.error)
            XCTAssertTrue(engine.autoMixEnabled)
        }
    }

    @MainActor
    func testAutoMixSkipsSelfRepeatAndSameSongTransitions() async throws {
        actor PlanCounter {
            var count = 0
            func record() { count += 1 }
        }
        let counter = PlanCounter()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audioA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 6)
        let audioB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 6)

        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            await counter.record()
            return AutoMixTransitionPlan(
                kind: .fallback,
                outgoingStartTime: 4,
                incomingStartTime: 0,
                duration: 2,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let trackA = LibrarySongItem(id: "song-a", title: "A", artist: "Artist", album: "Album",
                                     albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let model = NowPlayingModel(queue: [trackA], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        let savedAutoMixEnabled = model.isAutoMixEnabled
        defer {
            model.isAutoMixEnabled = savedAutoMixEnabled
            model.shutdownPlayback()
            engine.shutdown()
        }

        model.isAutoMixEnabled = true
        model.repeatMode = .one
        model.configurePlayback(resolveURL: { $0 == "song-a" ? audioA : audioB },
                                persistenceURL: root.appendingPathComponent("queue.json"))

        func waitForStatus(_ expected: String) async throws {
            for _ in 0..<100 {
                if engine.autoMixStatus == expected { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Expected autoMixStatus '\(expected)', got '\(engine.autoMixStatus ?? "nil")'")
        }

        // Case 1: Repeat One skips AutoMix planning and reports single-loop status.
        model.startCurrent()
        try await waitForStatus("单曲循环时不使用 AutoMix，将完整播放并重头开始。")
        let afterRepeatOne = await counter.count
        XCTAssertEqual(afterRepeatOne, 0)

        // Case 2: Consecutive duplicate entries of the same song (different entryIDs) skip AutoMix planning.
        engine.load(
            url: audioA,
            nextURL: audioA,
            songID: "song-a",
            nextSongID: "song-a",
            entryID: UUID(),
            nextEntryID: UUID(),
            nextDisablesAutoMix: false,
            autoplay: false
        )
        try await waitForStatus("相同曲目连续播放，使用常规衔接。")
        let afterDuplicateSong = await counter.count
        XCTAssertEqual(afterDuplicateSong, 0)

        // Case 3: Distinct songs still invoke AutoMix planning normally.
        engine.load(
            url: audioA,
            nextURL: audioB,
            songID: "song-a",
            nextSongID: "song-b",
            entryID: UUID(),
            nextEntryID: UUID(),
            nextDisablesAutoMix: false,
            autoplay: false
        )
        for _ in 0..<100 {
            if await counter.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let afterDistinctSongs = await counter.count
        XCTAssertEqual(afterDistinctSongs, 1)
        await model.flushQueuePersistence()
    }

    @MainActor
    func testEnablingAutoMixMidPlaybackDoesNotInterruptOrError() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let audioA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 6)
        let audioB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 6)

        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = false
        engine.load(
            url: audioA,
            nextURL: audioB,
            songID: "song-a",
            nextSongID: "song-b",
            entryID: UUID(),
            nextEntryID: UUID(),
            autoplay: true
        )
        for _ in 0..<100 where !engine.isPlaying && engine.error == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.error, "Before toggle error: \(engine.error ?? "")")
        XCTAssertTrue(engine.isPlaying, "Should be playing before AutoMix toggle")

        // Toggle AutoMix ON mid-playback (same as Queue AutoMix button)
        engine.crossfadeEnabled = false
        engine.autoMixEnabled = true
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(engine.error, "After enabling AutoMix mid-playback error: \(engine.error ?? "")")
        XCTAssertTrue(engine.isPlaying, "Should keep playing after enabling AutoMix mid-playback")

        // Toggle AutoMix OFF and back ON
        engine.autoMixEnabled = false
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(engine.error, "After disabling AutoMix error: \(engine.error ?? "")")
        XCTAssertTrue(engine.isPlaying, "Should keep playing after disabling AutoMix")

        engine.autoMixEnabled = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(engine.error, "After re-enabling AutoMix error: \(engine.error ?? "")")
        XCTAssertTrue(engine.isPlaying, "Should keep playing after re-enabling AutoMix")

        // Load a fresh track while AutoMix is OFF (attached directly to mainMixerNode), then enable AutoMix mid-playback.
        engine.autoMixEnabled = false
        engine.load(
            url: audioB,
            nextURL: audioA,
            songID: "song-b",
            nextSongID: "song-a",
            entryID: UUID(),
            nextEntryID: UUID(),
            autoplay: true
        )
        for _ in 0..<100 where !engine.isPlaying && engine.error == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(engine.error)
        XCTAssertTrue(engine.isPlaying)
        engine.autoMixEnabled = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(engine.error, "After enabling AutoMix on fresh track error: \(engine.error ?? "")")
        XCTAssertTrue(engine.isPlaying, "Should keep playing after enabling AutoMix on fresh track")
    }

    private func solidCoverPNG(_ color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        return try XCTUnwrap(image.pngData())
    }

    @MainActor
    func testLockScreenSyncsMetadataArtworkFavoriteAndSeekDuringAutoMixHandoff() async throws {
        // Let the test-host app settle initial startup restoration before asserting on shared Now Playing state.
        try await Task.sleep(for: .milliseconds(350))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urlA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 6)
        let urlB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 6)

        let defaults = UserDefaults.standard
        let previousImmersive = defaults.object(forKey: AppDefaultsKey.immersiveModeEnabled)
        defaults.set(true, forKey: AppDefaultsKey.immersiveModeEnabled)
        defer {
            if let previousImmersive {
                defaults.set(previousImmersive, forKey: AppDefaultsKey.immersiveModeEnabled)
            } else {
                defaults.removeObject(forKey: AppDefaultsKey.immersiveModeEnabled)
            }
        }

        let songA = LibrarySongItem(
            id: "first", title: "First", artist: "Artist A", album: "Album A", albumArtist: "Artist A",
            trackNumber: 1, artwork: .missing, artworkData: try solidCoverPNG(.systemPink), isFavorite: false
        )
        let songB = LibrarySongItem(
            id: "second", title: "Second", artist: "Artist B", album: "Album B", albumArtist: "Artist B",
            trackNumber: 2, artwork: .missing, artworkData: try solidCoverPNG(.systemTeal), isFavorite: true
        )

        let model = NowPlayingModel(queue: [songA, songB], currentIndex: 0, isPlaying: true)
        model.repeatMode = .off
        model.isSongTransitionEnabled = true
        var favoriteToggles: [String] = []
        var favorites: [String: Bool] = ["first": false, "second": true]
        model.configureFavorites(StubPlaybackFavoriteService(
            resolve: { favorites[$0.id] },
            toggle: { song in
                favoriteToggles.append(song.id)
                favorites[song.id] = !(favorites[song.id] ?? false)
            }
        ))

        let stateURL = root.appendingPathComponent("queue.json")
        model.configurePlayback(
            resolveURL: { id in id == "first" ? urlA : (id == "second" ? urlB : nil) },
            persistenceURL: stateURL
        )
        defer { model.shutdownPlayback() }
        model.startCurrent()

        for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await model.mediaSession?.waitForArtworkPreloadForTesting()

        let center = MPNowPlayingInfoCenter.default()
        let commands = MPRemoteCommandCenter.shared()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "First")
        XCTAssertFalse(commands.likeCommand.isActive)
        XCTAssertTrue(commands.nextTrackCommand.isEnabled)

        // Simulate active AutoMix visual handoff from First -> Second while outgoing deck is still fading out.
        let now = ProcessInfo.processInfo.systemUptime
        let handoff = AutoMixHandoff(
            startedAt: now,
            outgoingFraction: 0.4,
            incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 3.5, hostTimestamp: now, rate: 1.0, duration: 6.0)
        )
        model.audio?.setAutoMixHandoffForTesting(handoff)

        // Lock Screen metadata, preloaded 3:4 artwork, favorite state, and next-track availability
        // must immediately switch to Second in sync with the in-app player.
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Second")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, "second")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double ?? 0, 6.0, accuracy: 0.1)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? 0, 3.5, accuracy: 0.5)
        XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork)
        XCTAssertTrue(commands.likeCommand.isActive, "Lock Screen favorite indicator must reflect incoming AutoMix track")
        XCTAssertFalse(commands.nextTrackCommand.isEnabled, "Next command must reflect destination track being last in queue")

        // Tapping Lock Screen favorite during AutoMix handoff must toggle Second, not First.
        model.toggleCurrentFavoriteFromRemote()
        XCTAssertEqual(favoriteToggles, ["second"])
        XCTAssertFalse(commands.likeCommand.isActive)

        // Scrubbing Lock Screen progress bar during AutoMix handoff must seek cleanly into Second.
        model.seek(to: 2.0, source: .remote)
        XCTAssertEqual(model.current.id, "second")
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Second")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double ?? -1, 2.0, accuracy: 0.5)
        XCTAssertTrue(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork)
        await model.flushQueuePersistence()
    }

    @MainActor
    func testAutoMixNaturalCompletionUpdatesLockScreenWithImmersiveArtwork() async throws {
        try await Task.sleep(for: .milliseconds(350))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urlA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 3)
        let urlB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 4)

        let defaults = UserDefaults.standard
        let previousImmersive = defaults.object(forKey: AppDefaultsKey.immersiveModeEnabled)
        defaults.set(true, forKey: AppDefaultsKey.immersiveModeEnabled)
        defer {
            if let previousImmersive {
                defaults.set(previousImmersive, forKey: AppDefaultsKey.immersiveModeEnabled)
            } else {
                defaults.removeObject(forKey: AppDefaultsKey.immersiveModeEnabled)
            }
        }

        let songA = LibrarySongItem(
            id: "auto-a", title: "Auto A", artist: "Artist A", album: "Album A", albumArtist: "Artist A",
            trackNumber: 1, artwork: .missing, artworkData: try solidCoverPNG(.systemOrange)
        )
        let songB = LibrarySongItem(
            id: "auto-b", title: "Auto B", artist: "Artist B", album: "Album B", albumArtist: "Artist B",
            trackNumber: 2, artwork: .missing, artworkData: try solidCoverPNG(.systemIndigo)
        )

        let model = NowPlayingModel(queue: [songA, songB], currentIndex: 0, isPlaying: true)
        model.repeatMode = .off
        model.isSongTransitionEnabled = true
        let stateURL = root.appendingPathComponent("queue.json")
        model.configurePlayback(
            resolveURL: { id in id == "auto-a" ? urlA : (id == "auto-b" ? urlB : nil) },
            persistenceURL: stateURL
        )
        defer { model.shutdownPlayback() }
        model.startCurrent()

        for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await model.mediaSession?.waitForArtworkPreloadForTesting()

        // Seek near end of track 1 so AutoMix / gapless transition naturally advances to track 2.
        model.seek(to: 2.1, source: .remote)
        for _ in 0..<200 where model.current.id != "auto-b" {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(model.current.id, "auto-b", "Playback should advance smoothly into Auto B with AutoMix enabled")
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Auto B")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String, "auto-b")
        XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork)
        await model.flushQueuePersistence()
    }

    @MainActor
    func testInsertNextDuringActiveAutoMixHandoffAnchorsAfterDestinationAndHandlesRepeatAllWrap() async throws {
        try await Task.sleep(for: .milliseconds(200))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let urlA = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 6)
        let urlB = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 6)
        let urlC = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("c.wav"), seconds: 6)
        let urlX = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("x.wav"), seconds: 6)

        func track(_ id: String, _ title: String, _ no: Int) -> LibrarySongItem {
            LibrarySongItem(id: id, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
                            trackNumber: no, artwork: .missing)
        }
        let urls = ["a": urlA, "b": urlB, "c": urlC, "x": urlX]

        // Case 1: Normal order [a, b, c], outgoing = a (0), incoming AutoMix destination = b (1).
        do {
            let model = NowPlayingModel(queue: [track("a", "A", 1), track("b", "B", 2), track("c", "C", 3)],
                                        currentIndex: 0, isPlaying: true)
            model.originalOrder = model.entryIDs
            model.repeatMode = .off
            model.isAutoMixEnabled = true
            model.configurePlayback(resolveURL: { urls[$0] }, persistenceURL: root.appendingPathComponent("q1.json"))
            defer { model.shutdownPlayback() }
            model.startCurrent()
            for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
                try await Task.sleep(for: .milliseconds(20))
            }

            let destinationEntryBefore = model.occurrences[1].id
            let now = ProcessInfo.processInfo.systemUptime
            let handoff = AutoMixHandoff(
                startedAt: now,
                outgoingFraction: 0.5,
                incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 1.0, hostTimestamp: now, rate: 1.0, duration: 6.0)
            )
            model.audio?.setAutoMixHandoffForTesting(handoff)
            XCTAssertEqual(model.activeAutoMixDestination?.index, 1)
            XCTAssertEqual(model.preparedEntry, destinationEntryBefore)

            model.insertNext([track("x", "X", 4)])

            XCTAssertEqual(model.queue.map(\.id), ["a", "b", "x", "c"], "insertNext must place X right after incoming destination B")
            XCTAssertEqual(model.currentIndex, 0, "Outgoing track index must stay on A")
            XCTAssertEqual(model.activeAutoMixDestination?.index, 1, "Active handoff destination must remain B without tearing down incoming deck")
            XCTAssertEqual(model.preparedEntry, destinationEntryBefore, "prepareNext() must NOT tear down live incoming deck during handoff")
            let insertedEntry = model.occurrences[2].id
            XCTAssertEqual(model.originalOrder, [model.occurrences[0].id, destinationEntryBefore, insertedEntry, model.occurrences[3].id])

            // When handoff completes, B becomes current and X is automatically prepared next.
            model.handleEngineAdvanced(resource: nil, handoff: handoff)
            XCTAssertEqual(model.currentIndex, 1)
            XCTAssertEqual(model.current.id, "b")
            XCTAssertEqual(model.preparedEntry, insertedEntry)
            await model.flushQueuePersistence()
        }

        // Case 2: repeatMode == .all wrap-around [a, b], outgoing = b (1), incoming AutoMix destination = a (0).
        do {
            let model = NowPlayingModel(queue: [track("a", "A", 1), track("b", "B", 2)],
                                        currentIndex: 1, isPlaying: true)
            model.originalOrder = model.entryIDs
            model.repeatMode = .all
            model.isAutoMixEnabled = true
            model.configurePlayback(resolveURL: { urls[$0] }, persistenceURL: root.appendingPathComponent("q2.json"))
            defer { model.shutdownPlayback() }
            model.startCurrent()
            for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
                try await Task.sleep(for: .milliseconds(20))
            }

            let destinationEntryBefore = model.occurrences[0].id
            let outgoingEntryBefore = model.occurrences[1].id
            let now = ProcessInfo.processInfo.systemUptime
            let handoff = AutoMixHandoff(
                startedAt: now,
                outgoingFraction: 0.5,
                incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 1.5, hostTimestamp: now, rate: 1.0, duration: 6.0)
            )
            model.audio?.setAutoMixHandoffForTesting(handoff)
            XCTAssertEqual(model.activeAutoMixDestination?.index, 0)
            XCTAssertEqual(model.preparedEntry, destinationEntryBefore)

            model.insertNext([track("x", "X", 4)])

            XCTAssertEqual(model.queue.map(\.id), ["a", "x", "b"], "Wrap-around insertNext must place X at index 1 right after destination A (0)")
            XCTAssertEqual(model.currentIndex, 2, "currentIndex must increment so it still points to outgoing track B")
            XCTAssertEqual(model.occurrences[model.currentIndex].id, outgoingEntryBefore)
            XCTAssertEqual(model.activeAutoMixDestination?.index, 0, "Wrap-around handoff destination must remain A (0)")
            XCTAssertEqual(model.preparedEntry, destinationEntryBefore)
            let insertedEntry = model.occurrences[1].id
            XCTAssertEqual(model.originalOrder, [destinationEntryBefore, insertedEntry, outgoingEntryBefore])

            model.handleEngineAdvanced(resource: nil, handoff: handoff)
            XCTAssertEqual(model.currentIndex, 0)
            XCTAssertEqual(model.current.id, "a")
            XCTAssertEqual(model.preparedEntry, insertedEntry)
            await model.flushQueuePersistence()
        }
    }

    @MainActor
    func testOnlineArtworkArrivalDuringAutoMixHandoffAndAdjacent3x4Preload() async throws {
        try await Task.sleep(for: .milliseconds(250))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url1 = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("1.wav"), seconds: 6)
        let url2 = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("2.wav"), seconds: 6)
        let url3 = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("3.wav"), seconds: 6)

        let defaults = UserDefaults.standard
        let previousImmersive = defaults.object(forKey: AppDefaultsKey.immersiveModeEnabled)
        defaults.set(true, forKey: AppDefaultsKey.immersiveModeEnabled)
        defer {
            if let previousImmersive {
                defaults.set(previousImmersive, forKey: AppDefaultsKey.immersiveModeEnabled)
            } else {
                defaults.removeObject(forKey: AppDefaultsKey.immersiveModeEnabled)
            }
        }

        let cover1URL = root.appendingPathComponent("cover1.png")
        let cover2URL = root.appendingPathComponent("cover2.png")
        let cover3URL = root.appendingPathComponent("cover3.png")
        try solidCoverPNG(.systemRed).write(to: cover1URL)
        try solidCoverPNG(.systemGreen).write(to: cover2URL)
        try solidCoverPNG(.systemBlue).write(to: cover3URL)

        let s1 = LibrarySongItem(
            id: "netease:42:1", title: "Online 1", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 1, artwork: .file(cover1URL), artworkURL: cover1URL
        )
        let s2NoCover = LibrarySongItem(
            id: "netease:42:2", title: "Online 2", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 2, artwork: .missing, artworkURL: nil
        )
        let s3NoCover = LibrarySongItem(
            id: "netease:42:3", title: "Online 3", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 3, artwork: .missing, artworkURL: nil
        )

        let model = NowPlayingModel(queue: [s1, s2NoCover, s3NoCover], currentIndex: 0, isPlaying: true)
        model.restoreOnlineIdentity(ownerID: "42")
        model.repeatMode = .off
        model.isAutoMixEnabled = true
        let urls = ["netease:42:1": url1, "netease:42:2": url2, "netease:42:3": url3]
        model.configurePlayback(resolveURL: { urls[$0] }, persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }
        model.startCurrent()
        for _ in 0..<100 where !(model.isPlaying && model.audio?.isPlaybackConfirmed == true) {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Start AutoMix handoff into Online 2 while Online 2 still has no cover!
        let now = ProcessInfo.processInfo.systemUptime
        let handoff = AutoMixHandoff(
            startedAt: now,
            outgoingFraction: 0.4,
            incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 1.0, hostTimestamp: now, rate: 1.0, duration: 6.0)
        )
        model.audio?.setAutoMixHandoffForTesting(handoff)
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Online 2")
        XCTAssertNil(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork])

        // 1. Online 2's cover arrives DURING the active AutoMix handoff -> must immediately update Lock Screen!
        let s2WithCover = LibrarySongItem(
            id: "netease:42:2", title: "Online 2", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 2, artwork: .file(cover2URL), artworkURL: cover2URL
        )
        let publishesBeforeS2 = model.mediaSessionPublishCountForTesting
        model.updateArtwork(["netease:42:2": s2WithCover])
        XCTAssertGreaterThan(model.mediaSessionPublishCountForTesting, publishesBeforeS2)
        XCTAssertTrue(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork)
        for _ in 0..<100 where center.nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])

        // 2. Online 3's cover arrives later while Online 2 is still the target (no target change) ->
        //    must refresh adjacent 3:4 preload so advancing to Online 3 has synchronous 3:4 artwork immediately!
        let s3WithCover = LibrarySongItem(
            id: "netease:42:3", title: "Online 3", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 3, artwork: .file(cover3URL), artworkURL: cover3URL
        )
        let publishesBeforeS3 = model.mediaSessionPublishCountForTesting
        model.updateArtwork(["netease:42:3": s3WithCover])
        XCTAssertEqual(model.mediaSessionPublishCountForTesting, publishesBeforeS3, "Non-target cover arrival should preload without republishing current Now Playing")
        await model.mediaSession?.waitForArtworkPreloadForTesting()

        model.select(2)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Online 3")
        XCTAssertNotNil(center.nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(center.nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork,
                      "Preloaded late-arriving online cover must provide synchronous 3:4 Lock Screen artwork on track advance")
        await model.flushQueuePersistence()
    }

    func testAutoMixPCMReaderToleratesTrailingID3v1EOFOnFLAC() throws {
        let bundle = Bundle(for: AutoMixEnhancementsTests.self)
        let fixtureURL = try XCTUnwrap(
            bundle.url(forResource: "audio-local-tags", withExtension: "flac", subdirectory: "Fixtures/Downloads")
                ?? bundle.url(forResource: "audio-local-tags", withExtension: "flac")
        )
        var flacWithID3v1 = try Data(contentsOf: fixtureURL)
        flacWithID3v1.append(Data("TAG".utf8))
        flacWithID3v1.append(Data(repeating: UInt8(ascii: "X"), count: 125))

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("automix-id3-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try flacWithID3v1.write(to: tempURL)

        let reader = try AutoMixPCMReader(url: tempURL)
        var window: [Float] = []
        var totalSamples = 0
        while try reader.nextWindow(into: &window) {
            totalSamples += window.count
        }
        XCTAssertGreaterThan(totalSamples, 0)
        XCTAssertGreaterThan(Double(totalSamples) / Double(BeatNetFeatureExtractor.sampleRate), reader.duration * 0.8)
    }
}

extension AutoMixEnhancementsTests {
    @MainActor func testDisablingArmedAutoMixRewindsIncomingBeforeFade() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 8)
        let b = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("b.wav"), seconds: 12)
        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            .init(
                kind: .smart, outgoingStartTime: 2, incomingStartTime: 4, duration: 3, outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1)
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true
        engine.load(url: a, nextURL: b, songID: "a", nextSongID: "b", autoplay: true)
        for _ in 0..<180 {
            let pos = await Task { @PlaybackAudioActor () -> Double? in
                guard backend.mixStartHostTime != nil, !backend.isCrossfading else { return nil }
                backend.setAutoMixEnabled(false, sequence: 100)
                return backend.incoming.currentPlaybackTime
            }.value
            if let pos {
                XCTAssertEqual(pos, 0, accuracy: 0.01)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never armed")
    }

    func testBundledAutoMixModelsProduceVocalWindows() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("a.wav"), seconds: 8)
        let result = try await AutoMixAudioAnalyzer.analyzeLocalFile(a)
        XCTAssertFalse(result.track.vocalWindows.isEmpty)
    }
}

extension AutoMixEnhancementsTests {
    private func songWithOptionalTailBeats(duration: Double, beatStart: Double? = nil, silence: Int = 0) -> AnalyzedSong
    {
        let beats = beatStart.map { Array(stride(from: $0, to: duration, by: 0.5)) } ?? []
        let bars = beatStart.map { Array(stride(from: $0, to: duration, by: 2.0)) } ?? []
        let side = AutoMixBeatSide(beats: beats, downbeats: bars, bpm: 120, confidence: 0.98)
        let loudness =
            [Float](repeating: -120, count: silence * 50)
            + [Float](repeating: -12, count: (Int(duration) - silence) * 50)
        return .init(
            duration: duration,
            track: .init(
                bpm: beats.isEmpty ? 0 : 120, confidence: beats.isEmpty ? 0 : 0.98,
                beats: beats, downbeats: bars, regionStart: 0,
                normalizedEnergy: [], loudnessDecibels: loudness, lowFrequencyRatios: [],
                midFrequencyRatios: [], highFrequencyRatios: [], spectralNovelty: [],
                modelBeatActivations: [], modelDownbeatActivations: [],
                tailBeats: beats.isEmpty ? nil : side))
    }

    func testIncomingTailBeatsNeverAnchorTheIntro() throws {
        let plan = try AutoMixTransitionPlanner.plan(
            from: makeSongAnalysis(duration: 180),
            to: songWithOptionalTailBeats(duration: 300, beatStart: 241), threshold: .standard)
        XCTAssertEqual(plan.kind, .fallback)
        XCTAssertEqual(plan.incomingStartTime, 0)
    }

    func testAutoMixOverlapFitsShortIncomingTrack() throws {
        for next in [
            songWithOptionalTailBeats(duration: 5), makeSongAnalysis(duration: 5),
            makeSongAnalysis(duration: 18, bpm: 100), makeSongAnalysis(duration: 24, bpm: 100),
            songWithOptionalTailBeats(duration: 12, silence: 10)
        ] {
            let plan = try AutoMixTransitionPlanner.plan(
                from: makeSongAnalysis(duration: 180),
                to: next, threshold: .standard)
            let input = (plan.duration - plan.inStartDelay) * max(1, plan.incomingStartPlaybackRate)
            XCTAssertLessThanOrEqual(plan.incomingStartTime + input, next.duration - 0.5)
        }
    }

    func testNoBeatFallbackTrimsLeadingSilence() throws {
        let next = songWithOptionalTailBeats(duration: 180, silence: 10)
        let plan = try AutoMixTransitionPlanner.plan(
            from: makeSongAnalysis(duration: 180),
            to: next, threshold: .standard)
        XCTAssertEqual(plan.incomingStartTime, next.track.leadingAudibleTime(), accuracy: 0.2)
    }

    // MARK: - Phase 3b: AutoMix Tempo-Stretch Timeline Anchor & Mid-Transition Sub-State Invariants

    @MainActor
    func testAutoMixTempoStretchTransitionWindowUpdatesPlaybackRateAndHandoffTimelineAnchor() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("stretch_a.wav"), seconds: 8)
        let b = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("stretch_b.wav"), seconds: 8)

        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 1.4,
                incomingStartTime: 0.5,
                duration: 2.2,
                outgoingEndPlaybackRate: 1.06,
                incomingStartPlaybackRate: 0.94,
                styleID: .bassSwap
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        var advanced = false
        engine.onAdvanced = { _ in advanced = true }
        engine.autoMixEnabled = true
        engine.load(url: a, nextURL: b, songID: "stretch-a", nextSongID: "stretch-b", autoplay: true)

        var observedStretchedOutgoingRate: Double?
        var observedHandoffRate: Double?
        var observedHandoffElapsedDelta: Double?

        for _ in 0..<350 where !advanced {
            let probe = await Task { @PlaybackAudioActor () -> (Bool, Double, Double?, Double?) in
                let isAutoMixFade = backend.transitionPhase.isAutoMixCrossfading
                let outgoingRate = backend.effectivePlaybackRate(at: backend.player.currentPlaybackTime)
                var handoffRate: Double?
                var handoffDelta: Double?
                if let handoff = backend.transitionPhase.mixHandoff,
                   let incomingNow = backend.incoming.currentPlaybackTime {
                    handoffRate = handoff.incomingTimeline.rate
                    let projected = handoff.incomingTimeline.elapsed(at: ProcessInfo.processInfo.systemUptime)
                    handoffDelta = abs(projected - incomingNow)
                }
                return (isAutoMixFade, outgoingRate, handoffRate, handoffDelta)
            }.value
            if probe.0 {
                if probe.1 > 1.005 {
                    observedStretchedOutgoingRate = max(observedStretchedOutgoingRate ?? 0, probe.1)
                }
                if let hr = probe.2, observedHandoffRate == nil {
                    observedHandoffRate = hr
                    observedHandoffElapsedDelta = probe.3
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(advanced, "Tempo-stretched AutoMix transition must complete handoff to incoming track")
        let peakOutgoingRate = try XCTUnwrap(observedStretchedOutgoingRate,
                                             "Outgoing effectivePlaybackRate must track tempo-stretch (>1.0) during AutoMix crossfade")
        XCTAssertGreaterThan(peakOutgoingRate, 1.01)
        XCTAssertLessThanOrEqual(peakOutgoingRate, 1.07)

        let capturedHandoffRate = try XCTUnwrap(observedHandoffRate,
                                                "AutoMix handoff must capture incoming timeline anchor during tempo-stretched blend")
        XCTAssertLessThan(capturedHandoffRate, 0.995,
                          "Incoming handoff timeline anchor rate must reflect beat-locked tempo stretch (<1.0) instead of hardcoded 1.0")
        XCTAssertGreaterThanOrEqual(capturedHandoffRate, 0.92)
        if let delta = observedHandoffElapsedDelta {
            XCTAssertLessThan(delta, 0.25, "Incoming timeline anchor projection must stay aligned with incoming deck time")
        }

        let postHandoff = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Double) in
            (
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.deckReplacementState.isIdle,
                backend.player.effects?.playbackRate ?? 1.0
            )
        }.value
        XCTAssertTrue(postHandoff.0, "TransitionPhase must return to idle after AutoMix handoff")
        XCTAssertTrue(postHandoff.1, "OutputHoldState must remain idle after AutoMix handoff")
        XCTAssertTrue(postHandoff.2, "DeckReplacementState must remain idle after AutoMix handoff")
        XCTAssertEqual(postHandoff.3, 1.0, accuracy: 0.01, "Promoted incoming deck must settle back to 1.0x rate")
    }

    @MainActor
    func testMidAutoMixInterruptionsReturnAllBackendSubStatesToIdleInvariants() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("int_a.wav"), seconds: 10)
        let b = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("int_b.wav"), seconds: 10)

        // Case 1: Mid-AutoMix seek clears active AutoMix phase and leaves all sub-states clean.
        do {
            let backend = PlaybackAudioBackend { _, _, _, _, _ in
                AutoMixTransitionPlan(
                    kind: .smart,
                    outgoingStartTime: 1.5,
                    incomingStartTime: 1.0,
                    duration: 4.0,
                    outgoingEndPlaybackRate: 1.04,
                    incomingStartPlaybackRate: 0.96
                )
            }
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }
            engine.autoMixEnabled = true
            engine.load(url: a, nextURL: b, songID: "int-a", nextSongID: "int-b", autoplay: true)

            var enteredCrossfade = false
            for _ in 0..<220 {
                enteredCrossfade = await Task { @PlaybackAudioActor in backend.transitionPhase.isAutoMixCrossfading }.value
                if enteredCrossfade { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(enteredCrossfade, "Expected backend to enter .autoMixCrossfading before seek interruption")

            let afterSeek = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Float, Float) in
                backend.seek(to: 0.5, generation: 1, sequence: 99)
                return (
                    !backend.transitionPhase.isCrossfading && backend.transitionPhase.mixStartHostTime == nil && backend.transitionPhase.mixHandoff == nil,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle,
                    backend.player.effects?.playbackRate == 1.0,
                    backend.player.volume,
                    backend.incoming.volume
                )
            }.value
            XCTAssertTrue(afterSeek.0, "Seeking mid-AutoMix must clear active crossfade, host start time, and handoff")
            XCTAssertTrue(afterSeek.1, "OutputHoldState must be idle after mid-AutoMix seek")
            XCTAssertTrue(afterSeek.2, "DeckReplacementState must be idle after mid-AutoMix seek")
            XCTAssertTrue(afterSeek.3, "Outgoing AutoMix effects rate must reset to 1.0 after mid-AutoMix seek")
            XCTAssertEqual(afterSeek.4, 1.0, accuracy: 0.001)
            XCTAssertEqual(afterSeek.5, 0.0, accuracy: 0.001)
        }

        // Case 2: Mid-AutoMix disable returns TransitionPhase, OutputHoldState, and DeckReplacementState to idle.
        do {
            let backend = PlaybackAudioBackend { _, _, _, _, _ in
                AutoMixTransitionPlan(
                    kind: .smart,
                    outgoingStartTime: 1.5,
                    incomingStartTime: 2.0,
                    duration: 4.0,
                    outgoingEndPlaybackRate: 1.04,
                    incomingStartPlaybackRate: 0.96
                )
            }
            let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
            defer { engine.shutdown() }
            engine.autoMixEnabled = true
            engine.load(url: a, nextURL: b, songID: "dis-a", nextSongID: "dis-b", autoplay: true)

            var enteredCrossfade = false
            for _ in 0..<220 {
                enteredCrossfade = await Task { @PlaybackAudioActor in backend.transitionPhase.isAutoMixCrossfading }.value
                if enteredCrossfade { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(enteredCrossfade, "Expected backend to enter .autoMixCrossfading before disabling AutoMix")

            let afterDisable = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Double?, Float, Float) in
                backend.setAutoMixEnabled(false, sequence: 100)
                return (
                    backend.transitionPhase.isIdle,
                    backend.outputHoldState.isIdle,
                    backend.deckReplacementState.isIdle,
                    backend.incoming.currentPlaybackTime,
                    backend.player.volume,
                    backend.incoming.volume
                )
            }.value
            XCTAssertTrue(afterDisable.0, "Disabling AutoMix mid-crossfade must return TransitionPhase to idle")
            XCTAssertTrue(afterDisable.1, "Disabling AutoMix mid-crossfade must leave OutputHoldState idle")
            XCTAssertTrue(afterDisable.2, "Disabling AutoMix mid-crossfade must leave DeckReplacementState idle")
            XCTAssertEqual(try XCTUnwrap(afterDisable.3), 0, accuracy: 0.01, "Incoming deck must rewind to 0")
            XCTAssertEqual(afterDisable.4, 1.0, accuracy: 0.001)
            XCTAssertEqual(afterDisable.5, 0.0, accuracy: 0.001)
        }
    }

    @MainActor
    func testAutoMixTempoStretchIncomingHandoffTimelineRefreshesRateWhenOutgoingIsUnstretched() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("handoff_ramp_a.wav"), seconds: 10)
        let b = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("handoff_ramp_b.wav"), seconds: 10)

        // Real AutoMixTransitionPlanner plans keep outgoingEndPlaybackRate == 1.0 while incoming
        // starts tempo-stretched (e.g. 0.88x) and glides back to 1.0x across the final 22% of the blend.
        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .smart,
                outgoingStartTime: 1.2,
                incomingStartTime: 0.5,
                duration: 3.6,
                outgoingEndPlaybackRate: 1.0,
                incomingStartPlaybackRate: 0.88,
                styleID: .bassSwap
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        var advanced = false
        var publishedHandoffTimelines: [PlaybackTimelineAnchor] = []
        let recordHandoff: @MainActor () -> Void = {
            if let timeline = engine.autoMixHandoff?.incomingTimeline,
               publishedHandoffTimelines.last != timeline {
                publishedHandoffTimelines.append(timeline)
            }
        }
        engine.onStateChange = recordHandoff
        engine.onTimeChange = recordHandoff
        engine.onAdvanced = { _ in advanced = true }
        engine.autoMixEnabled = true
        engine.load(url: a, nextURL: b, songID: "ramp-a", nextSongID: "ramp-b", autoplay: true)

        var maxProjectionDrift: Double = 0
        for _ in 0..<400 where !advanced {
            recordHandoff()
            if let timeline = engine.autoMixHandoff?.incomingTimeline {
                let incomingNow = await Task { @PlaybackAudioActor () -> Double? in
                    guard backend.transitionPhase.isAutoMixCrossfading else { return nil }
                    return backend.incoming.currentPlaybackTime
                }.value
                if let incomingNow {
                    let projected = timeline.elapsed(at: ProcessInfo.processInfo.systemUptime)
                    maxProjectionDrift = max(maxProjectionDrift, abs(projected - incomingNow))
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(advanced, "Tempo-stretched AutoMix blend must complete handoff to incoming track")
        let initialTimeline = try XCTUnwrap(
            publishedHandoffTimelines.first,
            "Engine must publish autoMixHandoff.incomingTimeline once incoming becomes dominant"
        )
        let peakRate = publishedHandoffTimelines.map(\.rate).max() ?? initialTimeline.rate
        let distinctRates = Set(publishedHandoffTimelines.map { ($0.rate * 100).rounded() })

        XCTAssertLessThan(
            initialTimeline.rate,
            0.91,
            "Initial handoff incomingTimeline.rate must reflect capture-time stretch (~0.88x)"
        )
        XCTAssertGreaterThan(
            peakRate,
            0.94,
            "Published engine.autoMixHandoff.incomingTimeline.rate must refresh upward during incoming tempo glide even when outgoing stays at 1.0x"
        )
        XCTAssertGreaterThan(
            peakRate - initialTimeline.rate,
            0.05,
            "Incoming handoff timeline rate must not stay frozen at capture rate across the second half of the blend"
        )
        XCTAssertGreaterThanOrEqual(
            distinctRates.count,
            2,
            "Expected multiple refreshed incomingTimeline anchors as incoming rate ramps toward 1.0x"
        )
        XCTAssertLessThan(
            maxProjectionDrift,
            0.25,
            "Refreshed incomingTimeline projection must remain aligned with incoming deck time"
        )

        let postHandoff = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Double) in
            (
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.deckReplacementState.isIdle,
                backend.player.effects?.playbackRate ?? 1.0
            )
        }.value
        XCTAssertTrue(postHandoff.0, "TransitionPhase must return to idle after handoff")
        XCTAssertTrue(postHandoff.1, "OutputHoldState must remain idle after handoff")
        XCTAssertTrue(postHandoff.2, "DeckReplacementState must remain idle after handoff")
        XCTAssertEqual(postHandoff.3, 1.0, accuracy: 0.01)
    }
}
