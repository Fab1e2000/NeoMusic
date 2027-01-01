import AVFoundation
import MediaPlayer
import Network
import Synchronization
import XCTest
@testable import NeoMusic

extension PlayerEngineTests {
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
        let backend = PlaybackAudioBackend(graph: graph)
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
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
        XCTAssertTrue(backend.graph === graph)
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

    func testEngineRetryPreservesElapsedDuringRetryDelayAndStopsAfterRapidRepeatFailures() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let song = LibrarySongItem(id: "netease:12:99", title: "Cloud Track", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true,
                                    playbackRetryDelays: [.milliseconds(120), .milliseconds(120)],
                                    playbackRetryStabilityDuration: 3.0,
                                    makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }

        var resolveCount = 0
        model.configurePlayback(resolveResource: { _ in
            resolveCount += 1
            return PlaybackResource(url: file)
        }, persistenceURL: state)
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off

        // Start playback at 1.0s, then advance timeline to 5.0s before simulating a failure.
        model.startCurrent(at: 1.0)
        try await waitUntil { resolveCount == 1 && engine.isPlaybackConfirmed }

        let failAt: Double = 5.0
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: failAt,
            duration: 12.0,
            playbackRate: 1.0,
            isStreamingNetwork: true,
            canPreloadNetwork: true,
            failedNextURL: nil,
            error: nil,
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))

        // Failure #1: during the 120ms retry delay, elapsed must stay at ~5.0s (never jump back to 1.0s).
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: failAt,
            duration: 12.0,
            playbackRate: 0,
            isStreamingNetwork: true,
            canPreloadNetwork: false,
            failedNextURL: nil,
            error: "音频解码失败（错误码 -1）",
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))
        XCTAssertTrue(model.retryingPlayback)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.liveElapsed, failAt, accuracy: 0.15, "Elapsed must not snap back to stale position during retry")

        model.seek(to: 8, source: .interaction)
        try await waitUntil { resolveCount == 2 && engine.isPlaybackConfirmed }
        XCTAssertEqual(model.liveElapsed, 8, accuracy: 0.5)
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: failAt,
            duration: 12.0,
            playbackRate: 0,
            isStreamingNetwork: true,
            canPreloadNetwork: false,
            failedNextURL: nil,
            error: "音频解码失败（错误码 -1）",
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))
        XCTAssertTrue(model.retryingPlayback)
        XCTAssertNil(model.errorMessage)

        // Retry #2 confirms playback briefly, then immediately fails again -> retries must now exhaust without looping.
        try await waitUntil { resolveCount == 3 && engine.isPlaybackConfirmed }
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: failAt,
            duration: 12.0,
            playbackRate: 0,
            isStreamingNetwork: true,
            canPreloadNetwork: false,
            failedNextURL: nil,
            error: "音频解码失败（错误码 -1）",
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))
        XCTAssertFalse(model.retryingPlayback)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.errorMessage, NowPlayingModel.unifiedPlaybackErrorMessage)
        XCTAssertEqual(resolveCount, 3)
    }

    func testEngineRetryResetsCounterAfterSustainedHealthyPlayback() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let song = LibrarySongItem(id: "netease:12:100", title: "Recoverable Track", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true,
                                    playbackRetryDelays: [.milliseconds(20)],
                                    playbackRetryStabilityDuration: 0.12,
                                    makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }

        var resolveCount = 0
        model.configurePlayback(resolveResource: { _ in
            resolveCount += 1
            return PlaybackResource(url: file)
        }, persistenceURL: state)
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off

        model.startCurrent(at: 1.0)
        try await waitUntil { resolveCount == 1 && engine.isPlaybackConfirmed }

        // First transient failure consumes the single retry budget.
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: 2.0,
            duration: 12.0,
            playbackRate: 0,
            isStreamingNetwork: true,
            canPreloadNetwork: false,
            failedNextURL: nil,
            error: "音频解码失败（错误码 -1）",
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))
        try await waitUntil { resolveCount == 2 && engine.isPlaybackConfirmed }

        // Wait past the stability window so the retry counter resets.
        try await Task.sleep(for: .milliseconds(160))

        // A later unrelated transient error should still get a fresh automatic retry and recover.
        engine.applySnapshotForTesting(PlaybackBackendSnapshot(
            generation: engine.currentGenerationForTesting,
            sequence: UInt64.max,
            isLoading: false,
            isCrossfading: false,
            elapsed: 2.2,
            duration: 12.0,
            playbackRate: 0,
            isStreamingNetwork: true,
            canPreloadNetwork: false,
            failedNextURL: nil,
            error: "音频解码失败（错误码 -1）",
            hostTimestamp: ProcessInfo.processInfo.systemUptime
        ))
        try await waitUntil { resolveCount == 3 && engine.isPlaybackConfirmed }
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPlaying)
    }

    func testLocalFileUnsupportedByAVAudioFileFallsBackToFFmpegPlayback() async throws {
        let wavURL = try PlayerTestFixtures.silentAudio(seconds: 4)
        let fallbackURL = FileManager.default.temporaryDirectory.appendingPathComponent("fallback-\(UUID().uuidString).ogg")
        defer {
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: fallbackURL)
        }
        try FileManager.default.copyItem(at: wavURL, to: fallbackURL)
        XCTAssertThrowsError(try AVAudioFile(forReading: fallbackURL), "Fixture extension should force AVAudioFile open failure")

        let engine = LocalPlaybackEngine(activateSession: { true })
        defer { engine.shutdown() }
        engine.load(url: fallbackURL, autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed && engine.duration > 3.0 }
        XCTAssertNil(engine.error)
        XCTAssertFalse(engine.isStreamingNetwork)
    }
}

extension PlayerEngineTests {
    @MainActor func testOnlineLongTrackSkipsAnalysisTransfer() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let short = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("short.wav"), seconds: 25)
        let long = root.appendingPathComponent("long.wav")
        try PlayerTestFixtures.writeLongAudio(at: long)
        let (server, base) = try await serveAudio(long)
        defer { server.cancel() }
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true
        engine.load(url: short, songID: "short", autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed && engine.canPreloadNetwork }
        let called = Mutex(false)
        let src = AutoMixRemoteSource(version: "test") {
            called.withLock { $0 = true }
            throw CancellationError()
        }
        engine.prepareNext(
            resource: PlaybackResource(url: base.appendingPathComponent("song.wav"), songID: "long", autoMixSource: src)
        )
        try await waitUntil { engine.autoMixStatus?.contains("长音频") == true || called.withLock { $0 } }
        XCTAssertFalse(called.withLock { $0 })
        XCTAssertTrue(engine.autoMixStatus?.contains("长音频") == true)

        let (shortServer, shortBase) = try await serveAudio(short)
        defer { shortServer.cancel() }
        engine.prepareNext(
            resource: PlaybackResource(url: shortBase.appendingPathComponent("song.wav"), songID: "normal", autoMixSource: src)
        )
        try await waitUntil { called.withLock { $0 } }
    }
}

extension PlayerEngineTests {
    func testOnlineAutoMixSharesPlaybackTransfers() async throws {
        try await checkSharedPlayback(temporary: false)
    }

    func testOnlineAutoMixPromotesTemporaryFile() async throws {
        try await checkSharedPlayback(temporary: true)
    }

    private func checkSharedPlayback(temporary: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NeteaseMusicStore(directory: root, defaults: autoplayTestDefaults())
        await store.activate(NeteaseSavedSession(profile: NeteaseProfile(userID: 1, nickname: "Test", avatarURL: nil),
                                                 credential: try NeteaseCredential(musicU: "fixture")), refresh: false)
        store.streamCache.allowsCellular = true
        if temporary {
            store.streamCache.limit = .disabled
            await store.streamCache.refreshUsage()
        }
        let file = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("audio.wav"), seconds: 25)
        let nextFile = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("next.wav"), seconds: 18)
        let payloads = try [Data(contentsOf: file), Data(contentsOf: nextFile)]
        let counts = Mutex([0, 0])
        func resource(_ id: Int, _ base: URL) -> PlaybackResource {
            store.updateNetworkType(isCellular: false)
            let stream = NeteaseMusicStream(url: base.appendingPathComponent("song.wav"),
                                             expiresAt: Date().addingTimeInterval(300), quality: .lossless,
                                             fileExtension: "wav", byteCount: Int64(payloads[id - 1].count))
            let (cache, source) = store.playbackAttachments(owner: 1, songID: Int64(id), stream: stream,
                                                           autoMixEnabled: true)
            return PlaybackResource(url: stream.url, songID: String(id), autoMixSource: source, streamCache: cache)
        }
        let (first, a) = try await serveAudio(file, onFullResponse: { counts.withLock { $0[0] += 1 } })
        defer { first.cancel() }
        let (second, b) = try await serveAudio(nextFile, onFullResponse: { counts.withLock { $0[1] += 1 } })
        defer { second.cancel() }
        let analyzed = Mutex(false)
        let backend = PlaybackAudioBackend { _, outgoing, _, incoming, _ in
            XCTAssertEqual(try Data(contentsOf: outgoing), payloads[0])
            XCTAssertEqual(try Data(contentsOf: incoming), payloads[1])
            analyzed.withLock { $0 = true }
            guard temporary else { throw AutoMixAnalysisError.noPlan }
            return AutoMixTransitionPlan(kind: .smart, outgoingStartTime: 3, incomingStartTime: 1,
                                         duration: 2, outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1)
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true
        var advanced = false
        engine.onAdvancedResource = { resource, handoff, _ in
            XCTAssertEqual(resource?.songID, "2")
            XCTAssertNotNil(handoff)
            advanced = true
        }
        engine.load(resource: resource(1, a), autoplay: true)
        try await waitUntil { engine.isPlaybackConfirmed && engine.canPreloadNetwork }
        engine.prepareNext(resource: resource(2, b))
        try await waitUntil { analyzed.withLock { $0 } }
        if temporary {
            try await waitUntil({ advanced }, seconds: 9)
            XCTAssertEqual(store.streamCache.cachedBytes, 0)
        } else {
            try await waitUntil { engine.autoMixStatus?.contains("常规衔接") == true }
        }
        XCTAssertEqual(counts.withLock { $0 }, [1, 1])
        XCTAssertTrue(engine.isPlaybackConfirmed)
        XCTAssertNil(engine.error)
    }
}

extension PlayerEngineTests {
    func testRetryReplacesUninitializedAudioGraph() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        try await checkUninitializedAudioGraph(url: file)
    }

    func testStreamingRetryReplacesUninitializedAudioGraph() async throws {
        let file = try PlayerTestFixtures.silentAudio(seconds: 12)
        defer { try? FileManager.default.removeItem(at: file) }
        let (server, base) = try await serveAudio(file)
        defer { server.cancel() }
        try await checkUninitializedAudioGraph(url: base.appendingPathComponent("song.wav"))
    }

    private func checkUninitializedAudioGraph(url: URL) async throws {
        let failedEngine = Mutex<ObjectIdentifier?>(nil)
        let graph = SharedAudioGraph(startEngine: { engine in
            let broken = failedEngine.withLock { first in
                if first == nil { first = ObjectIdentifier(engine) }
                return first == ObjectIdentifier(engine)
            }
            if broken { throw NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_Uninitialized)) }
            try engine.start()
        })
        let backend = PlaybackAudioBackend(graph: graph)
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let song = LibrarySongItem(id: "route", title: "Route", artist: "", album: "", albumArtist: "",
                                   trackNumber: 1, artwork: .missing)
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: true,
                                    defaults: autoplayTestDefaults(), playbackRetryDelays: [.milliseconds(10), .milliseconds(10)],
                                    makeAudioEngine: { engine })
        let state = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: state) }
        model.isAutoMixEnabled = true
        model.configurePlayback(resolveResource: { id in
            PlaybackResource(url: url, songID: id)
        }, persistenceURL: state)
        model.startCurrent(at: 2)
        try await waitUntil { engine.isPlaybackConfirmed || model.errorMessage != nil }
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(engine.isPlaybackConfirmed)
        XCTAssertGreaterThanOrEqual(engine.elapsed, 1.95)
        XCTAssertFalse(backend.graph === graph)
        let enabled = await Task { @PlaybackAudioActor in backend.graph.autoMixEnabled }.value
        XCTAssertTrue(enabled)
    }
}
