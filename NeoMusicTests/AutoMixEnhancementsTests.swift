import AVFoundation
import Foundation
import FrontAMPages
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
        XCTAssertEqual(compatiblePlan.duration, 16, accuracy: 0.5)
        XCTAssertEqual(clashingPlan.duration, 4, accuracy: 0.5)
        XCTAssertLessThan(clashingPlan.duration, compatiblePlan.duration)
    }

    func testFallbackCrossfadeTrimsDeadLeadingAndTrailingSilence() throws {
        let outgoing = makeSongAnalysis(duration: 60, confidence: 0.1, trailingSilence: 10)
        let incoming = makeSongAnalysis(duration: 60, confidence: 0.1, leadingSilence: 6)

        let plan = try AutoMixTransitionPlanner.plan(from: outgoing, to: incoming, threshold: .standard)
        XCTAssertEqual(plan.kind, .fallback)
        // Outgoing audible audio ends at 50s (+0.15s tail margin), not 60s.
        XCTAssertEqual(plan.outgoingStartTime + plan.duration, 50.15, accuracy: 0.25)
        // Incoming audible audio begins at 6s (-0.1s breath room), not 0s.
        XCTAssertEqual(plan.incomingStartTime, 5.9, accuracy: 0.25)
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
    func testNeteaseAutoMixAnalysisCacheVersionMatchesV3() {
        XCTAssertEqual(NeteaseAutoMixFiles.analysisDirectoryName, "BeatNet-4934cc9-v3")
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
}
