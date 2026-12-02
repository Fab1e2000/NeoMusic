import AVFoundation
import Synchronization
import Foundation
import XCTest
@testable import NeoMusic

final class AutoMixPlaybackTests: XCTestCase {
    func testBeatNetPartialWindowMatchesExplicitZeroPadding() throws {
        let extractor = try BeatNetFeatureExtractor()
        let windowSize = BeatNetFeatureExtractor.sampleRate * Int(BeatNetFeatureExtractor.windowDuration)
        for count in [0, 1, 441, 706, BeatNetFeatureExtractor.sampleRate + 23, windowSize - 1] {
            let samples = (0..<count).map { Float($0 % 59 - 29) / 64 }
            let fullWindow = samples + Array(repeating: Float.zero, count: windowSize - count)
            let expected = try extractor.extract(from: fullWindow)
            let partial = try extractor.extract(from: samples)
            XCTAssertTrue(partial.values == expected.values, "\(count) PCM samples")
            XCTAssertTrue(partial.normalizedEnergy == expected.normalizedEnergy, "\(count) PCM samples")
            XCTAssertTrue(partial.loudnessDecibels == expected.loudnessDecibels, "\(count) PCM samples")
            XCTAssertTrue(partial.lowFrequencyRatios == expected.lowFrequencyRatios, "\(count) PCM samples")
            XCTAssertTrue(partial.midFrequencyRatios == expected.midFrequencyRatios, "\(count) PCM samples")
            XCTAssertTrue(partial.highFrequencyRatios == expected.highFrequencyRatios, "\(count) PCM samples")
            XCTAssertTrue(partial.spectralNovelty == expected.spectralNovelty, "\(count) PCM samples")
        }
    }

    func testBeatNetRejectsNonfiniteOrOverflowingPCMAndCancelsBetweenFFTChunks() throws {
        let extractor = try BeatNetFeatureExtractor()
        for sample: Float in [.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            XCTAssertThrowsError(try extractor.extract(from: [sample])) { error in
                guard case AutoMixAnalysisError.invalidAudioBuffer = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        var chunks = 0
        XCTAssertThrowsError(try extractor.extract(from: Array(repeating: 0, count: 441 * 40)) {
            chunks += 1
            if chunks == 2 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(chunks, 2)
        let valid = try extractor.extract(from: [0])
        XCTAssertTrue(valid.values.allSatisfy(\.isFinite))
    }

    func testOnlyLastWaiterCancellationStopsSharedAnalysisBeforePrediction() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("song.caf")
        try Data([1]).write(to: audio)
        let song = AnalyzedSong(duration: 1, track: .init(bpm: 120, confidence: 1, beats: [0], downbeats: [0],
            regionStart: 0, normalizedEnergy: [], loudnessDecibels: [], lowFrequencyRatios: [], midFrequencyRatios: [],
            highFrequencyRatios: [], spectralNovelty: [], modelBeatActivations: [], modelDownbeatActivations: []))
        for cancelBoth in [true, false] {
            let gate = AsyncStream<Void>.makeStream()
            let predictions = Atomic<Int>(0)
            let cache = AutoMixAnalysisCache(directory: directory.appendingPathComponent(UUID().uuidString)) { _ in
                for await _ in gate.stream { break }
                try Task.checkCancellation()
                predictions.wrappingAdd(1, ordering: .relaxed)
                return song
            }
            func awaitWaiters(_ number: Int) async {
                let deadline = ContinuousClock.now + .seconds(5)
                while await cache.pendingWaiterCount != number && ContinuousClock.now < deadline { await Task.yield() }
                let count = await cache.pendingWaiterCount
                XCTAssertEqual(count, number)
            }
            let firstFinished = expectation(description: "Cancelled analysis consumer returned")
            let first = Task {
                defer { firstFinished.fulfill() }
                return try await cache.song(id: "shared", url: audio)
            }
            let second = Task { try await cache.song(id: "shared", url: audio) }
            await awaitWaiters(2)
            first.cancel()
            await fulfillment(of: [firstFinished], timeout: 2)
            await awaitWaiters(1)
            XCTAssertEqual(predictions.load(ordering: .relaxed), 0)
            if cancelBoth {
                second.cancel()
                await awaitWaiters(0)
            }
            gate.continuation.finish()
            do { _ = try await first.value; XCTFail("Cancelled consumer received analysis") } catch is CancellationError {}
            if cancelBoth {
                do { _ = try await second.value; XCTFail("Cancelled consumer received analysis") } catch is CancellationError {}
            } else {
                let result = try await second.value
                XCTAssertEqual(result.duration, song.duration)
            }
            XCTAssertEqual(predictions.load(ordering: .relaxed), cancelBoth ? 0 : 1)
        }
    }

    func testModelAnalyzesLocalPCMAndInvalidatesPersistedAnalysisWhenFileChanges() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.caf")
        let second = directory.appendingPathComponent("second.caf")
        try AutoMixFixture.write(at: first, bpm: 120, root: 110)
        try AutoMixFixture.write(at: second, bpm: 125, root: 130.81)
        let store = directory.appendingPathComponent("cache")
        let cache = AutoMixAnalysisCache(directory: store)
        let a = try await cache.song(id: "local/file-a", url: first)
        let b = try await cache.song(id: "local/file-b", url: second)
        let reopened = AutoMixAnalysisCache(directory: store) { _ in throw AutoMixAnalysisError.modelMissing }
        let saved = try await reopened.song(id: "local/file-a", url: first)
        XCTAssertEqual(saved.track.beats, a.track.beats)
        XCTAssertEqual(saved.track.confidence, a.track.confidence)
        XCTAssertFalse(saved.track.beats.isEmpty)
        let plan = try AutoMixTransitionPlanner.plan(from: saved, to: b, threshold: .relaxed)
        XCTAssertGreaterThan(plan.duration, 0)
        try FileManager.default.removeItem(at: store)
        let warm = try await reopened.song(id: "local/file-a", url: first)
        XCTAssertEqual(warm.track.beats, saved.track.beats)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: first.path)
        do {
            _ = try await reopened.song(id: "local/file-a", url: first)
            XCTFail("Changed file reused its analysis")
        } catch AutoMixAnalysisError.modelMissing {}
        do {
            _ = try await cache.song(id: "remote", url: URL(string: "https://example.com/stream")!)
            XCTFail("Incomplete stream reached analysis")
        } catch AutoMixAnalysisError.unsupportedFile {}
    }

    func testOnlineAnalysisQuotaEvictsOnlyItsAccountAndPreservesLeasedAudio() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("audio.caf")
        try Data([1]).write(to: input)
        let accountA = root.appendingPathComponent("account-a")
        let accountB = root.appendingPathComponent("account-b")
        let access = AutoMixFileAccess()
        let a = AutoMixFileLease(url: input, version: "v1", analysisDirectory: accountA, access: access) {}
        let b = AutoMixFileLease(url: input, version: "v1", analysisDirectory: accountB, access: AutoMixFileAccess()) {}
        let generated = AnalyzedSong(duration: 20, track: AutoMixTrackAnalysis(
            bpm: 120, confidence: 1, beats: [0, 0.5, 1], downbeats: [0],
            regionStart: 0, normalizedEnergy: [], loudnessDecibels: [], lowFrequencyRatios: [],
            midFrequencyRatios: [], highFrequencyRatios: [], spectralNovelty: [],
            modelBeatActivations: [], modelDownbeatActivations: []))
        let analyzed = Atomic<Int>(0)
        let cache = AutoMixAnalysisCache(onlineEntryLimit: 1) { _ in
            analyzed.wrappingAdd(1, ordering: .relaxed)
            return generated
        }
        _ = try await cache.song(id: "one", url: input, lease: a)
        _ = try await cache.song(id: "one", url: input, lease: b)
        let old = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: accountA, includingPropertiesForKeys: nil).first)
        _ = try await cache.song(id: "two", url: input, lease: a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: accountA.path).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
        _ = try await cache.song(id: "one", url: input, lease: b)
        XCTAssertEqual(analyzed.load(ordering: .relaxed), 3)
        _ = try await cache.song(id: "one", url: input, lease: a)
        XCTAssertEqual(analyzed.load(ordering: .relaxed), 4)

        let temporary = root.appendingPathComponent("cannot-cache")
        let oversized = AutoMixFileLease(url: input, version: "v1", analysisDirectory: temporary, access: access) {}
        let noDisk = AutoMixAnalysisCache(onlineByteLimit: 1) { _ in generated }
        let uncached = try await noDisk.song(id: "large", url: input, lease: oversized)
        XCTAssertEqual(uncached.track.beats, generated.track.beats)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        access.invalidate()
        do {
            _ = try await cache.song(id: "revoked", url: input, lease: a)
            XCTFail("A revoked account cannot access or repopulate analysis")
        } catch is CancellationError {}
        XCTAssertEqual(analyzed.load(ordering: .relaxed), 4)
    }

    func testLocalAnalysisBudgetsEvictOnlyDerivedEntriesAndLeaveAudioUntouched() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = directory.appendingPathComponent("analysis")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("original.caf")
        let original = Data([1, 2, 3])
        try original.write(to: audio)
        let unrelated = store.appendingPathComponent("artwork.plist")
        try original.write(to: unrelated)
        let song = AnalyzedSong(duration: 1, track: .init(bpm: 120, confidence: 1, beats: [0], downbeats: [0],
            regionStart: 0, normalizedEnergy: [], loudnessDecibels: [], lowFrequencyRatios: [], midFrequencyRatios: [],
            highFrequencyRatios: [], spectralNovelty: [], modelBeatActivations: [], modelDownbeatActivations: []))
        let cache = AutoMixAnalysisCache(directory: store, localEntryLimit: 1) { _ in song }
        _ = try await cache.song(id: "one", url: audio)
        let first = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: store.path).first { $0 != unrelated.lastPathComponent })
        _ = try await cache.song(id: "two", url: audio)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.path)
        XCTAssertEqual(files.count, 2)
        XCTAssertFalse(files.contains(first))
        let byteLimited = AutoMixAnalysisCache(directory: store, localByteLimit: 1) { _ in song }
        let result = try await byteLimited.song(id: "large", url: audio)
        XCTAssertEqual(result.track.beats, song.track.beats)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: store.path)), Set(files))
        XCTAssertEqual(try Data(contentsOf: audio), original)
        XCTAssertEqual(try Data(contentsOf: unrelated), original)
    }

    func testThresholdChoosesDifferentPlansForTheSameGrid() throws {
        let beats = (0..<200).map { Double($0) / 2 }
        func song(bpm: Double) -> AnalyzedSong {
            AnalyzedSong(duration: 100, track: AutoMixTrackAnalysis(
                bpm: bpm, confidence: 0.31, beats: beats, downbeats: stride(from: 0, to: 200, by: 4).map { beats[$0] },
                regionStart: 0, normalizedEnergy: [], loudnessDecibels: [], lowFrequencyRatios: [],
                midFrequencyRatios: [], highFrequencyRatios: [], spectralNovelty: [],
                modelBeatActivations: [], modelDownbeatActivations: []))
        }
        let a = song(bpm: 120), b = song(bpm: 123)
        let standard = try AutoMixTransitionPlanner.plan(from: a, to: b, threshold: .standard)
        XCTAssertEqual(standard.kind, .fallback)
        XCTAssertEqual(standard.outgoingStartTime, 84)
        XCTAssertEqual(standard.duration, 8)
        let relaxed = try AutoMixTransitionPlanner.plan(from: a, to: b, threshold: .relaxed)
        XCTAssertEqual(relaxed.kind, .smart)
        XCTAssertEqual(relaxed.outgoingEndPlaybackRate, 123.0 / 120, accuracy: 0.0001)
        XCTAssertEqual(relaxed.incomingStartPlaybackRate, 120.0 / 123, accuracy: 0.0001)
    }

    func testScoringKeepsCutAndScoreWithDifferentTemposAndSignals() throws {
        let duration = 121.0
        func track(bpm: Double, phase: Double) -> AutoMixTrackAnalysis {
            let interval = 60 / bpm
            let beats = (0..<Int(duration / interval)).map { Double($0) * interval + phase }
            let energy = (0..<Int(duration * 50)).map { Float(0.3 + 0.25 * sin(Double($0) * 0.037 + phase)) }
            return AutoMixTrackAnalysis(
                bpm: bpm, confidence: 0.8, beats: beats,
                downbeats: stride(from: 0, to: beats.count, by: 4).map { beats[$0] },
                regionStart: 0, normalizedEnergy: energy, loudnessDecibels: energy.map { -35 + $0 * 25 },
                lowFrequencyRatios: energy.map { 0.4 * $0 }, midFrequencyRatios: energy.map { 0.4 + 0.2 * $0 },
                highFrequencyRatios: energy.map { 0.6 - 0.6 * $0 }, spectralNovelty: energy,
                modelBeatActivations: energy, modelDownbeatActivations: energy)
        }
        let candidate = try XCTUnwrap(AutoMixTransitionScorer.bestCandidate(
            outgoing: track(bpm: 124, phase: 0), incoming: track(bpm: 124 / 1.04, phase: 0.1),
            outgoingDuration: duration, incomingDuration: duration, desiredOutgoingEnd: duration - 10,
            transitionDuration: 22, outgoingEndRate: 1.04, incomingStartRate: 1 / 1.04, skipsQuietOpening: true))
        XCTAssertEqual(candidate.outgoingStartTime, 86.12903225806451, accuracy: 0.000_001)
        XCTAssertEqual(candidate.incomingStartTime, 24.758064516129036, accuracy: 0.000_001)
        XCTAssertEqual(candidate.score, 0.16931210192276408, accuracy: 0.000_001)
    }

    @MainActor
    func testThresholdPersistsAndUnknownStoredValueUsesStandard() {
        let defaults = UserDefaults.standard
        let key = AppDefaultsKey.autoMixThreshold
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        defaults.set("unknown-option", forKey: key)
        let model = NowPlayingModel(queue: [], currentIndex: 0)
        XCTAssertEqual(model.autoMixThreshold, .standard)
        model.autoMixThreshold = .relaxed
        XCTAssertEqual(NowPlayingModel(queue: [], currentIndex: 0).autoMixThreshold, .relaxed)
    }

    @PlaybackAudioActor
    func testThresholdSwitchReplansPreparedPair() async throws {
        let standard = expectation(description: "first plan")
        let relaxed = expectation(description: "replaced plan")
        let backend = PlaybackAudioBackend { _, _, _, _, threshold in
            (threshold == .standard ? standard : relaxed).fulfill()
            return Self.shortPlan()
        }
        backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
        defer { backend.shutdown() }
        let url = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: url) }
        backend.setAutoMixEnabled(true, sequence: 1)
        backend.load(url: url, nextURL: url, songID: "a", nextSongID: "b", position: 0, generation: 1, sequence: 2)
        await fulfillment(of: [standard], timeout: 3)
        backend.setAutoMixThreshold(.relaxed)
        await fulfillment(of: [relaxed], timeout: 3)
    }

    private static func activatePlayback() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default)
        let active = try await session.activate()
        XCTAssertTrue(active)
    }

    private static func shortPlan() -> AutoMixTransitionPlan {
        AutoMixTransitionPlan(kind: .smart, outgoingStartTime: 1.5, incomingStartTime: 2,
                              duration: 0.75, outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
    }

    @PlaybackAudioActor
    func testLiveDeckPromotesAtPlannedCutAndSeekCancels() async throws {
        try await Self.activatePlayback()
        let url = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = PlaybackAudioBackend { _, _, _, _, _ in Self.shortPlan() }
        let firstHandoff = Mutex<AutoMixHandoff?>(nil)
        let cancelledHandoff = Mutex<AutoMixHandoff?>(nil)
        let completed = expectation(description: "actual AutoMix handoff")
        completed.assertForOverFulfill = true
        backend.bootstrap(onSnapshot: { snapshot in
            if snapshot.generation == 1, let handoff = snapshot.autoMixHandoff {
                firstHandoff.withLock { if $0 == nil { $0 = handoff } }
            }
            if snapshot.generation == 3 {
                cancelledHandoff.withLock { $0 = snapshot.autoMixHandoff }
            }
        }, onAdvanced: { previous, _, snapshot in
            XCTAssertEqual(previous, 1, "The cancelled mix must not emit a handoff")
            let startedAt = firstHandoff.withLock { $0?.startedAt }
            XCTAssertNotNil(startedAt)
            XCTAssertEqual(snapshot.autoMixHandoff?.startedAt, startedAt)
            XCTAssertGreaterThan(snapshot.hostTimestamp - (startedAt ?? snapshot.hostTimestamp), 0.1)
            XCTAssertGreaterThan(snapshot.autoMixHandoff?.outgoingFraction ?? 0, 0.1)
            XCTAssertLessThan(snapshot.autoMixHandoff?.outgoingFraction ?? 1, 0.5)
            completed.fulfill()
        }, onFinished: { _, _ in })
        defer { backend.shutdown() }
        backend.setAutoMixEnabled(true, sequence: 1)
        backend.load(url: url, nextURL: url, songID: "a", nextSongID: "b", position: 0, generation: 1, sequence: 2)
        let outgoing = backend.debugState().deckID
        let incoming = backend.debugState(prepared: true).deckID
        try await backend.player.waitUntilReady()
        backend.play(generation: 1, sequence: 3)
        let deadline = ContinuousClock.now + .seconds(6)
        while firstHandoff.withLock({ $0 == nil }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let crossover = try XCTUnwrap(firstHandoff.withLock { $0 })
        XCTAssertEqual(backend.debugState().deckID, outgoing)
        let outgoingGain = try XCTUnwrap(backend.autoMixOutput(prepared: false)).outputVolume
        XCTAssertGreaterThan(outgoingGain, 0)
        XCTAssertGreaterThan(try XCTUnwrap(backend.autoMixOutput(prepared: true)).outputVolume, outgoingGain)
        XCTAssertEqual(crossover.incomingTimeline.baseElapsed, 2.375, accuracy: 0.2)
        while backend.debugState().deckID != incoming && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        await fulfillment(of: [completed], timeout: 1)
        XCTAssertEqual(backend.debugState().deckID, incoming)
        XCTAssertEqual(try XCTUnwrap(backend.debugState().currentPlaybackTime), 2.75, accuracy: 0.35)
        backend.pause(generation: 1, sequence: 4)
        XCTAssertEqual(backend.debugState().deckID, incoming)
        XCTAssertEqual(backend.debugState().rate, 0)
        backend.play(generation: 1, sequence: 3)
        XCTAssertEqual(backend.debugState().rate, 0, "Older play cannot undo the new pause")

        backend.load(url: url, nextURL: url, songID: "a", nextSongID: "b", position: 0, generation: 3, sequence: 4)
        let first = backend.debugState().deckID
        try await backend.player.waitUntilReady()
        backend.play(generation: 3, sequence: 5)
        let limit = ContinuousClock.now + .seconds(4)
        while cancelledHandoff.withLock({ $0 == nil }) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(cancelledHandoff.withLock { $0 })
        XCTAssertTrue(backend.isCrossfading)
        backend.seek(to: 4, generation: 3, sequence: 6)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(backend.debugState().deckID, first)
        XCTAssertFalse(backend.isCrossfading)
        XCTAssertNil(cancelledHandoff.withLock { $0 })
        XCTAssertEqual(try XCTUnwrap(backend.debugState(prepared: true).currentPlaybackTime), 0, accuracy: 0.05)
    }

    @PlaybackAudioActor
    func testFailureUsesOrdinaryHandoffAndLateCancelledPlanCannotReplaceIt() async throws {
        try await Self.activatePlayback()
        let url = try PlayerTestFixtures.silentAudio(seconds: 3)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = PlaybackAudioBackend { _, _, id, _, _ in
            if id == "old" {
                try? await Task.sleep(for: .seconds(1))
                return Self.shortPlan()
            }
            throw AutoMixAnalysisError.noPlan
        }
        backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, snapshot in
            XCTAssertNil(snapshot.autoMixHandoff)
        }, onFinished: { _, _ in })
        defer { backend.shutdown() }
        backend.setAutoMixEnabled(true, sequence: 1)
        backend.load(url: url, nextURL: url, songID: "a", nextSongID: "old", position: 0, generation: 1, sequence: 2)
        try await Task.sleep(for: .milliseconds(50))
        backend.prepareNext(resource: .init(url: url, songID: "new"), generation: 1, sequence: 3)
        let next = backend.debugState(prepared: true).deckID
        try await backend.player.waitUntilReady()
        backend.play(generation: 1, sequence: 4)
        let deadline = ContinuousClock.now + .seconds(5)
        var smartFade = false
        while backend.debugState().deckID != next && ContinuousClock.now < deadline {
            smartFade = smartFade || backend.isCrossfading
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(smartFade)
        XCTAssertEqual(backend.debugState().deckID, next)
        XCTAssertLessThan(try XCTUnwrap(backend.debugState().currentPlaybackTime), 0.5)
    }
}
