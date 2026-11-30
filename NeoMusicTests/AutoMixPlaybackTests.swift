import AVFoundation
import Synchronization
import Foundation
import XCTest
@testable import NeoMusic

final class AutoMixPlaybackTests: XCTestCase {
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
