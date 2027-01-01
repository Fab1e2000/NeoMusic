import Foundation
import Synchronization
import XCTest
@testable import NeoMusic

private final class SingAlongSyncFlag: Sendable {
    private let done = Mutex(false)

    func markDone() {
        done.withLock { $0 = true }
    }

    var isDone: Bool {
        done.withLock { $0 }
    }
}

@MainActor
final class SingAlongPlaybackTests: XCTestCase {
    nonisolated private static let mockResponse = Mutex<Data>(Data())

    private final class MockURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let data = SingAlongPlaybackTests.mockResponse.withLock { $0 }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeClient(json: String) -> NeteaseMusicClient {
        Self.mockResponse.withLock { $0 = Data(json.utf8) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        return NeteaseMusicClient(transport: NeteaseAccountClient(session: session, deviceID: "test-device"))
    }

    private func makeSong(_ id: String, title: String = "Song", isOnline: Bool = false) -> LibrarySongItem {
        LibrarySongItem(
            id: id,
            title: title,
            artist: "Artist",
            album: "Album",
            albumArtist: "Artist",
            trackNumber: 1,
            artwork: .missing
        )
    }

    private func makeWAVFile(in dir: URL, name: String, channels: UInt16 = 2, seconds: Int = 1) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let sampleRate: UInt32 = 16_000
        let frames = 16_000 * seconds
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2
        let dataBytes = UInt32(frames * Int(blockAlign))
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
        var ba = blockAlign.littleEndian
        data.append(Data(bytes: &ba, count: 2))
        var bps = UInt16(16).littleEndian
        data.append(Data(bytes: &bps, count: 2))
        data.append(Data("data".utf8))
        var ds = dataBytes.littleEndian
        data.append(Data(bytes: &ds, count: 4))
        data.append(Data(count: Int(dataBytes)))
        try data.write(to: url)
        return url
    }

    private func makeTempDir() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent("SingAlongTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePlayer(songs: [LibrarySongItem], persistenceURL: URL) -> NowPlayingModel {
        let suite = "SingAlongPlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: false, elapsed: 0, defaults: defaults)
    }

    func testOfflineProbeRejectsBothMemoryCacheResultsWithoutLocalFile() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = NeteaseMusicStore(directory: dir)
        store.updateOfflineStatus(true)
        store.accompanimentCache[1] = .unavailable
        store.accompanimentCache[2] = .available(NeteaseMusicStream(
            url: URL(string: "https://example.com/accompaniment.m4a")!, expiresAt: .distantFuture,
            quality: .high, fileExtension: "m4a", isAccompaniment: true
        ))
        for id: Int64 in [1, 2] {
            do {
                _ = try await store.probeAccompaniment(songID: id)
                XCTFail("Offline probes require a local file")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .notConnectedToInternet)
            }
        }
    }

    func testInheritedAccompanimentTimeoutIsRecoverable() async throws {
        do {
            _ = try await NowPlayingModel.inheritedAccompaniment(timeout: .milliseconds(10)) {
                try await Task.sleep(for: .seconds(5))
                return nil
            }
            XCTFail("Expected a timeout")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    func testCachedOutgoingAccompanimentDisablesAutoMixWithoutLoopMessage() async {
        let status = await Task { @PlaybackAudioActor in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }
            backend.graph.autoMixEnabled = true
            backend.currentResource = PlaybackResource(url: URL(fileURLWithPath: "/a.m4a"), songID: "a",
                disablesAutoMix: true, channelMix: .fourChannelSingAlong(initialVocalLevel: 0.4))
            backend.preparedResource = PlaybackResource(url: URL(fileURLWithPath: "/b.wav"), songID: "b")
            backend.prepareAutoMix()
            return backend.autoMixStatus
        }.value
        XCTAssertTrue(status?.contains("跟唱") == true)
        XCTAssertFalse(status?.contains("单曲循环") == true)
    }

    func testSeekDuringReplacementRetainsOriginalAndRestoresVolume() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("original.wav"), seconds: 6)
        let replacement = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("replacement.wav"), seconds: 6)
        let state = try await Task { @PlaybackAudioActor in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }
            backend.load(url: original, nextURL: nil, position: 0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            let swap = Task { @PlaybackAudioActor in
                try await backend.replaceResource(resource: PlaybackResource(url: replacement),
                    expectedGeneration: 1, nextGeneration: 2, sequence: 3, fallbackElapsed: 0,
                    fadesTransition: true, onSwapped: { _ in true })
            }
            for _ in 0..<250 where backend.player.volume == 1 {
                try await Task.sleep(for: .milliseconds(2))
            }
            let fading = backend.player.volume < 1
            backend.seek(to: 3, generation: 1, sequence: 4)
            do {
                _ = try await swap.value
                return false
            } catch is CancellationError {
                return fading && backend.currentResource?.url == original && backend.player.volume == 1
                    && abs((backend.player.currentPlaybackTime ?? 0) - 3) < 0.15
            }
        }.value
        XCTAssertTrue(state)
    }

    func testButtonHiddenWhenAccompanyFlagIsFalseOrMissing() async throws {
        let credential = try NeteaseCredential(musicU: "test-token", csrf: "test-csrf")

        let falseClient = makeClient(json: """
        {"code":200,"data":[{"id":123,"url":"https://music.example.com/a.m4a","expi":1200,"level":"exhigh","type":"m4a","accompany":false}]}
        """)
        let falseStream = try await falseClient.accompanimentStream(id: 123, quality: .lossless, credential: credential)
        XCTAssertNil(falseStream)

        let missingClient = makeClient(json: """
        {"code":200,"data":[{"id":123,"url":"https://music.example.com/a.flac","expi":1200,"level":"lossless","type":"flac"}]}
        """)
        let missingStream = try await missingClient.accompanimentStream(id: 123, quality: .lossless, credential: credential)
        XCTAssertNil(missingStream)

        let trialClient = makeClient(json: """
        {"code":200,"data":[{"id":123,"url":"https://music.example.com/a.m4a","expi":1200,"level":"exhigh","type":"m4a","accompany":true,"freeTrialInfo":{}}]}
        """)
        let trialStream = try await trialClient.accompanimentStream(id: 123, quality: .lossless, credential: credential)
        XCTAssertNil(trialStream)
    }

    func testButtonShownOnlyAfterAccompanyTrueProbeSucceeds() async throws {
        let credential = try NeteaseCredential(musicU: "test-token", csrf: "test-csrf")
        let client = makeClient(json: """
        {"code":200,"data":[{"id":456,"url":"https://music.example.com/acc.m4a","expi":1200,"level":"exhigh","type":"m4a","size":2048,"accompany":1}]}
        """)
        let stream = try await client.accompanimentStream(id: 456, quality: .lossless, credential: credential)
        XCTAssertNotNil(stream)
        XCTAssertTrue(stream?.isAccompaniment == true)
        XCTAssertEqual(stream?.contentVersion, "accompany:exhigh")
        XCTAssertFalse(NeteaseAutoMixFiles.supports(try XCTUnwrap(stream)))

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makePlayer(songs: [makeSong("netease:1:456")], persistenceURL: dir.appendingPathComponent("playback.json"))
        let availabilityChanged = expectation(description: "availability changed")
        player.configureSingAlongPresentation(StubPlaybackSingAlongPresenter(
            onAvailabilityChanged: { availabilityChanged.fulfill() }
        ))

        XCTAssertFalse(player.isSingAlongAvailable(for: "netease:1:456"))
        player.configurePlayback(
            resolveResource: { _ in throw CocoaError(.fileReadNoSuchFile) },
            probeSingAlongAvailability: { _ in true },
            persistenceURL: dir.appendingPathComponent("playback.json")
        )
        await fulfillment(of: [availabilityChanged], timeout: 2.0)
        XCTAssertTrue(player.isSingAlongAvailable(for: "netease:1:456"))
    }

    func testTransientProbeErrorDoesNotPermanentlyMarkUnavailable() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = makePlayer(songs: [makeSong("netease:1:999")], persistenceURL: dir.appendingPathComponent("playback.json"))

        var attempts = 0
        player.configurePlayback(
            resolveResource: { _ in throw CocoaError(.fileReadNoSuchFile) },
            probeSingAlongAvailability: { _ in
                attempts += 1
                return attempts == 1 ? nil : true
            },
            persistenceURL: dir.appendingPathComponent("playback.json")
        )
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(player.isSingAlongAvailable(for: "netease:1:999"))
        XCTAssertFalse(player.singAlongUnavailableTrackIDs.contains("netease:1:999"))

        player.probeCurrentTrackSingAlongAvailabilityIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(player.isSingAlongAvailable(for: "netease:1:999"))
        XCTAssertEqual(attempts, 2)
    }

    func testAccompanimentCacheDoesNotOverwriteLosslessOriginalCache() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "SingAlongCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = OnlineAudioCacheStore(directory: dir, defaults: defaults)
        store.open(owner: 42)
        let original = NeteaseMusicStream(
            url: URL(string: "https://example.com/orig.flac")!,
            expiresAt: .distantFuture,
            quality: .lossless,
            fileExtension: "flac",
            checksum: "0123456789abcdef0123456789abcdef",
            isAccompaniment: false
        )
        let accompaniment = NeteaseMusicStream(
            url: URL(string: "https://example.com/acc.m4a")!,
            expiresAt: .distantFuture,
            quality: .high,
            fileExtension: "m4a",
            checksum: "fedcba9876543210fedcba9876543210",
            isAccompaniment: true
        )

        let origKey = OnlineAudioCacheStore.cacheKey(songID: 777, quality: .lossless, version: original.contentVersion, isAccompaniment: false)
        let accKey = OnlineAudioCacheStore.cacheKey(songID: 777, quality: .lossless, version: original.contentVersion, isAccompaniment: true)
        XCTAssertNotEqual(origKey, accKey)

        let audioDir = dir.appendingPathComponent("42/Audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let origFile = audioDir.appendingPathComponent(origKey).appendingPathExtension("flac")
        let accFile = audioDir.appendingPathComponent("777_accompany.m4a")
        try Data("orig-lossless".utf8).write(to: origFile)
        try Data("acc-4ch".utf8).write(to: accFile)

        XCTAssertEqual(
            store.cachedFileURL(owner: 42, songID: 777, stream: original)?.lastPathComponent,
            origFile.lastPathComponent
        )
        XCTAssertEqual(
            store.cachedFileURL(owner: 42, songID: 777, stream: accompaniment)?.lastPathComponent,
            accFile.lastPathComponent
        )
        XCTAssertEqual(
            store.cachedAccompanimentURL(owner: 42, songID: 777)?.lastPathComponent,
            accFile.lastPathComponent
        )
    }

    func testSingAlongPersistsAcrossSupportedTrackAndAutoClosesOnUnsupportedTrack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "a_orig.wav", channels: 2)
        let accA = try makeWAVFile(in: dir, name: "a_acc.wav", channels: 4)
        let origB = try makeWAVFile(in: dir, name: "b_orig.wav", channels: 2)
        let accB = try makeWAVFile(in: dir, name: "b_acc.wav", channels: 4)
        let origC = try makeWAVFile(in: dir, name: "c_orig.wav", channels: 2)

        let songs = [makeSong("A"), makeSong("B"), makeSong("C")]
        let player = makePlayer(songs: songs, persistenceURL: dir.appendingPathComponent("playback.json"))
        defer { player.audio?.stop() }

        var syncedStates: [(Bool, Double)] = []
        player.configureSingAlongPresentation(StubPlaybackSingAlongPresenter(
            onSync: { enabled, level in
                syncedStates.append((enabled, level))
            }
        ))
        player.configurePlayback(resolveResource: { id in
            switch id {
            case "A": return PlaybackResource(url: origA, quality: "lossless", songID: id)
            case "B": return PlaybackResource(url: origB, quality: "lossless", songID: id)
            default: return PlaybackResource(url: origC, quality: "lossless", songID: id)
            }
        }, resolveSingAlongResource: { id, vocalLevel in
            switch id {
            case "A":
                return PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                                        channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
            case "B":
                return PlaybackResource(url: accB, quality: "exhigh", songID: id, disablesAutoMix: true,
                                        channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
            default:
                return nil
            }
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        XCTAssertEqual(player.actualQuality, "lossless")

        // Enable sing-along on track A and adjust vocal level to 0.25.
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.4)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertEqual(player.actualQuality, "exhigh")

        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.25)
        XCTAssertEqual(player.singAlongVocalLevel, 0.25, accuracy: 0.0001)

        // Advance to supported track B -> stays ON with vocalLevel 0.25.
        player.select(1)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertEqual(player.singAlongVocalLevel, 0.25, accuracy: 0.0001)
        XCTAssertEqual(player.actualQuality, "exhigh")

        // Advance to unsupported track C -> auto-closes UI, remembers vocalLevel 0.25, falls back to lossless original.
        player.select(2)
        await player.waitForResourceResolution()
        XCTAssertFalse(player.isSingAlongEnabled)
        XCTAssertEqual(player.singAlongVocalLevel, 0.25, accuracy: 0.0001)
        XCTAssertEqual(player.actualQuality, "lossless")
        XCTAssertEqual(syncedStates.last?.0, false)
        XCTAssertEqual(syncedStates.last?.1 ?? -1, 0.25, accuracy: 0.0001)
    }

    func testDisablingSingAlongRestoresOriginalLosslessStreamAndRemembersVocalLevel() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "a_orig.wav", channels: 2)
        let accA = try makeWAVFile(in: dir, name: "a_acc.wav", channels: 4)

        let player = makePlayer(songs: [makeSong("A")], persistenceURL: dir.appendingPathComponent("playback.json"))
        defer { player.audio?.stop() }

        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                             channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        XCTAssertEqual(player.actualQuality, "lossless")

        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertEqual(player.actualQuality, "exhigh")
        XCTAssertEqual(player.singAlongVocalLevel, 0.2, accuracy: 0.0001)

        player.resolveCurrent(at: player.elapsed, replacing: true, requiringDownloadedFile: true)
        await player.waitForResourceResolution()
        XCTAssertEqual(player.loadedResourceURL, accA)
        XCTAssertTrue(player.isSingAlongEnabled)

        // Manually disable -> restores lossless original AND remembers 0.2 per user preference.
        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertFalse(player.isSingAlongEnabled)
        XCTAssertEqual(player.actualQuality, "lossless")
        XCTAssertEqual(player.singAlongVocalLevel, 0.2, accuracy: 0.0001)
    }

    func testSingAlongToggleCrossfadesContinuouslyWithoutPausingPlayback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origURL = try makeWAVFile(in: dir, name: "fade_orig.wav", channels: 2, seconds: 4)
        let accURL = try makeWAVFile(in: dir, name: "fade_acc.wav", channels: 4, seconds: 4)

        let backend = PlaybackAudioBackend()
        let recordedSnapshots = Mutex<[PlaybackBackendSnapshot]>([])
        let result = try await Task { @PlaybackAudioActor () -> (PlaybackBackendSnapshot, PlaybackBackendSnapshot, Float, Float, Int, Int, Bool) in
            backend.bootstrap(
                onSnapshot: { snapshot in
                    recordedSnapshots.withLock { $0.append(snapshot) }
                },
                onAdvanced: { _, _, _ in },
                onFinished: { _, _ in }
            )
            defer { backend.stop(generation: 99, sequence: 99) }

            let original = PlaybackResource(url: origURL, quality: "lossless", songID: "fade")
            backend.load(resource: original, next: nil, position: 0, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()
            try await Task.sleep(for: .milliseconds(80))

            recordedSnapshots.withLock { $0.removeAll() }
            let acc = PlaybackResource(
                url: accURL,
                quality: "exhigh",
                songID: "fade",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.3)
            )
            let start = ProcessInfo.processInfo.systemUptime
            let onSnapshot = try await backend.replaceResource(
                resource: acc,
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 3,
                fallbackElapsed: 0.1,
                fadesTransition: true,
                onSwapped: { _ in true }
            )
            let onElapsedMs = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)

            let offStart = ProcessInfo.processInfo.systemUptime
            let offSnapshot = try await backend.replaceResource(
                resource: original,
                expectedGeneration: 2,
                nextGeneration: 3,
                sequence: 4,
                fallbackElapsed: 0.2,
                fadesTransition: true,
                onSwapped: { _ in true }
            )
            let offElapsedMs = Int((ProcessInfo.processInfo.systemUptime - offStart) * 1000)
            return (
                onSnapshot,
                offSnapshot,
                backend.player.volume,
                backend.graph.masterVolume,
                onElapsedMs,
                offElapsedMs,
                backend.graph.engine.isRunning
            )
        }.value

        let snapshots = recordedSnapshots.withLock { $0 }
        XCTAssertFalse(snapshots.contains { $0.playbackRate == 0 }, "Continuous crossfade must not pause playback rate")
        XCTAssertEqual(result.2, 1.0, accuracy: 0.001, "active deck volume must be 1.0 after crossfade")
        XCTAssertEqual(result.3, 1.0, accuracy: 0.001, "masterVolume must remain 1.0 during crossfade")
        XCTAssertGreaterThanOrEqual(result.4, 45, "ON micro-crossfade + drain should take >= 45ms")
        XCTAssertGreaterThanOrEqual(result.5, 45, "OFF micro-crossfade + drain should take >= 45ms")
        XCTAssertGreaterThan(result.0.playbackRate, 0)
        XCTAssertGreaterThan(result.1.playbackRate, 0)
        XCTAssertTrue(result.6, "AVAudioEngine should stay running continuously")
    }

    func testSequentialSwapResumesPlaybackWhenNonTransportCommandsRaceOnSwapped() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let accURL = try makeWAVFile(in: dir, name: "fallback_acc.wav", channels: 4, seconds: 6)
        let origURL = try makeWAVFile(in: dir, name: "fallback_orig.wav", channels: 2, seconds: 6)

        let backend = PlaybackAudioBackend()
        let result = try await Task { @PlaybackAudioActor () -> (Bool, Float, Bool, Float, Double) in
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }

            let acc = PlaybackResource(
                url: accURL,
                quality: "exhigh",
                songID: "race-fallback",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.3)
            )
            backend.load(resource: acc, next: nil, position: 0.5, generation: 1, sequence: 1)
            backend.play(generation: 1, sequence: 2)
            try await backend.player.waitUntilReady()

            let original = PlaybackResource(url: origURL, quality: "lossless", songID: "race-fallback")
            _ = try await backend.replaceResource(
                resource: original,
                expectedGeneration: 1,
                nextGeneration: 2,
                sequence: 3,
                fallbackElapsed: 0.5,
                fadesTransition: false,
                onSwapped: { _ in
                    // Simulate concurrent seek + non-transport sequence bumps arriving during onSwapped.
                    let flag = SingAlongSyncFlag()
                    Task(priority: .userInteractive) { @PlaybackAudioActor in
                        backend.seek(to: 2.5, generation: 1, sequence: 4)
                        backend.setCrossfadeDuration(6, sequence: 5)
                        flag.markDone()
                    }
                    let deadline = Date().addingTimeInterval(2)
                    while !flag.isDone, Date() < deadline {
                        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.002))
                    }
                    return true
                }
            )
            try await Task.sleep(for: .milliseconds(80))
            return (
                backend.isPlaying,
                backend.player.rate,
                backend.graph.spatialOutput.isRunning,
                backend.graph.outputVolume,
                backend.player.currentPlaybackTime ?? -1
            )
        }.value

        XCTAssertTrue(result.0, "Backend must remain playing after raced seek during swap")
        XCTAssertGreaterThan(result.1, 0, "Promoted deck must actually start playing instead of staying paused")
        XCTAssertTrue(result.2, "Spatial output must be running after swap")
        XCTAssertGreaterThanOrEqual(result.3, 0.99, "Output volume must not remain muted")
        XCTAssertGreaterThanOrEqual(result.4, 2.4, "Deck should play from the raced seek target")
    }

    func testVocalCommandSequenceDropsStaleRestoreAndCancellationResyncsVocalLevel() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "cancel_orig.wav", channels: 2, seconds: 6)
        let accA = try makeWAVFile(in: dir, name: "cancel_acc.wav", channels: 4, seconds: 6)

        // Part 1: Out-of-order stale vocalSequence on restoreFullVocalOnActiveStream must not override newer setSingAlongVocalLevel.
        let activeLevel = try await Task { @PlaybackAudioActor () -> Float? in
            let backend = PlaybackAudioBackend()
            backend.bootstrap(onSnapshot: { _ in }, onAdvanced: { _, _, _ in }, onFinished: { _, _ in })
            defer { backend.shutdown() }
            let acc = PlaybackResource(
                url: accA,
                quality: "exhigh",
                songID: "seq-test",
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: 0.4)
            )
            backend.load(resource: acc, next: nil, position: 0, generation: 1, sequence: 1)
            try await backend.player.waitUntilReady()
            backend.setSingAlongVocalLevel(0.25, vocalSequence: 2)
            backend.restoreFullVocalOnActiveStream(vocalSequence: 1)
            try await Task.sleep(for: .milliseconds(220))
            return backend.player.activeVocalLevel
        }.value
        XCTAssertEqual(try XCTUnwrap(activeLevel), 0.25, accuracy: 0.001, "Stale restoreFullVocalOnActiveStream must not override newer setSingAlongVocalLevel")

        // Part 2: An unexpected cancellation during sing-along OFF transition must keep UI OFF
        // and restore full original vocal (1.0) rather than flipping the user back into karaoke mode.
        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongCancelSync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: false, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        var syncedStates: [(Bool, Double)] = []
        player.configureSingAlongPresentation(StubPlaybackSingAlongPresenter(
            onSync: { enabled, level in
                syncedStates.append((enabled, level))
            }
        ))
        var shouldCancelOriginal = false
        player.configurePlayback(resolveResource: { id in
            if shouldCancelOriginal {
                throw CancellationError()
            }
            return PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                             channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.25)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)

        shouldCancelOriginal = true
        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.25)
        await player.waitForResourceResolution()
        try await Task.sleep(for: .milliseconds(250))

        let postCancelVocal = await Task { @PlaybackAudioActor () -> Float? in
            backend.player.activeVocalLevel
        }.value
        XCTAssertFalse(player.isSingAlongEnabled, "Explicit sing-along exit must not flip UI back to ON on cancellation")
        XCTAssertEqual(player.singAlongVocalLevel, 0.25, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(postCancelVocal), 1.0, accuracy: 0.01, "Explicit sing-along exit must keep 100% original vocal")
        XCTAssertEqual(syncedStates.last?.0, false)
        XCTAssertEqual(syncedStates.last?.1 ?? -1, 0.25, accuracy: 0.0001)
    }

    func testExitingSingAlongThenImmediateSeekDuringResolutionCompletesOriginalAtNewPosition() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "win1_orig.wav", channels: 2, seconds: 8)
        let accA = try makeWAVFile(in: dir, name: "win1_acc.wav", channels: 4, seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongExitSeekWin1.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        var delayOriginalResolution = false
        player.configurePlayback(resolveResource: { id in
            if delayOriginalResolution {
                try await Task.sleep(for: .milliseconds(120))
            }
            return PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                             channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertEqual(player.actualQuality, "exhigh")

        // Window 1: Exit sing-along while original resource URL is still resolving, then immediately seek.
        delayOriginalResolution = true
        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.2)
        try await Task.sleep(for: .milliseconds(25))
        player.seek(to: 3.5, source: .interaction)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        let backendState = await Task { @PlaybackAudioActor () -> (Bool, URL?, Bool, Double) in
            (
                backend.currentResource?.isSingAlong == true,
                backend.currentResource?.url,
                backend.isPlaying,
                backend.player.currentPlaybackTime ?? -1
            )
        }.value
        XCTAssertFalse(player.isSingAlongEnabled, "Exiting sing-along + seek during URL resolution must stay OFF")
        XCTAssertEqual(player.actualQuality, "lossless")
        XCTAssertEqual(player.loadedResourceURL, origA)
        XCTAssertFalse(backendState.0, "Backend must complete swap to normal 2ch original track")
        XCTAssertEqual(backendState.1, origA)
        XCTAssertTrue(backendState.2)
        XCTAssertGreaterThanOrEqual(backendState.3, 3.4, "Playback must continue from the new seek position")
    }

    func testExitingSingAlongThenImmediateSeekDuringActiveSwapCompletesOriginalAtNewPosition() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "win2_orig.wav", channels: 2, seconds: 8)
        let accA = try makeWAVFile(in: dir, name: "win2_acc.wav", channels: 4, seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongExitSeekWin2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                             channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)

        // Window 2: Exit sing-along and seek right in the middle of the active crossfade/replacement.
        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.2)
        for _ in 0..<250 {
            let fading = await Task { @PlaybackAudioActor in backend.player.volume < 1 }.value
            if fading { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        player.seek(to: 3.8, source: .interaction)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        let backendState = await Task { @PlaybackAudioActor () -> (Bool, URL?, Bool, Double) in
            (
                backend.currentResource?.isSingAlong == true,
                backend.currentResource?.url,
                backend.isPlaying,
                backend.player.currentPlaybackTime ?? -1
            )
        }.value
        XCTAssertFalse(player.isSingAlongEnabled, "Exiting sing-along + seek mid-swap must never revert UI back to ON")
        XCTAssertEqual(player.actualQuality, "lossless")
        XCTAssertEqual(player.loadedResourceURL, origA)
        XCTAssertFalse(backendState.0, "Backend must retry replacement at the sought position and land on 2ch original")
        XCTAssertEqual(backendState.1, origA)
        XCTAssertTrue(backendState.2)
        XCTAssertGreaterThanOrEqual(backendState.3, 3.7, "Playback must land at the new seek position")
    }

    func testEnablingSingAlongThenImmediateSeekDuringActiveSwapCompletesSingAlongAtNewPosition() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "sym_orig.wav", channels: 2, seconds: 8)
        let accA = try makeWAVFile(in: dir, name: "sym_acc.wav", channels: 4, seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongEnterSeek.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                             channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Symmetric case: Enable sing-along and immediately seek mid-swap.
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.25)
        for _ in 0..<250 {
            let fading = await Task { @PlaybackAudioActor in backend.player.volume < 1 }.value
            if fading { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        player.seek(to: 3.6, source: .interaction)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        let backendState = await Task { @PlaybackAudioActor () -> (Bool, URL?, Float?, Bool, Double) in
            (
                backend.currentResource?.isSingAlong == true,
                backend.currentResource?.url,
                backend.player.activeVocalLevel,
                backend.isPlaying,
                backend.player.currentPlaybackTime ?? -1
            )
        }.value
        XCTAssertTrue(player.isSingAlongEnabled, "Enabling sing-along + seek mid-swap must complete sing-along at the new position")
        XCTAssertEqual(player.actualQuality, "exhigh")
        XCTAssertEqual(player.loadedResourceURL, accA)
        XCTAssertTrue(backendState.0)
        XCTAssertEqual(backendState.1, accA)
        XCTAssertEqual(try XCTUnwrap(backendState.2), 0.25, accuracy: 0.01)
        XCTAssertTrue(backendState.3)
        XCTAssertGreaterThanOrEqual(backendState.4, 3.5)
    }

    func testSingAlongHandoffPrefersFutureScheduleAndRejectsLateStartDoubling() throws {
        // Ready slightly ahead of live (from preload lookahead) is accepted immediately for exact `atHostTime: scheduled`.
        XCTAssertNil(try SingAlongHandoff.nextSeek(
            live: 30.000, ready: 30.055, attempts: 0, previousDuration: 0, duration: 180
        ))
        XCTAssertNil(try SingAlongHandoff.nextSeek(
            live: 30.000, ready: 30.120, attempts: 0, previousDuration: 0, duration: 180
        ))
        // Ready lagging 25ms behind live on attempt 0 must trigger re-alignment with lookahead
        // instead of starting late with Haas doubling.
        let catchUp = try XCTUnwrap(SingAlongHandoff.nextSeek(
            live: 30.025, ready: 30.000, attempts: 0, previousDuration: 0, duration: 180
        ))
        XCTAssertEqual(catchUp, 30.025 + SingAlongHandoff.localLookahead, accuracy: 0.0001)
        // Even on attempt 1, a 42ms lag (> 16ms Haas fusion window) must still re-seek instead of doubling.
        let retryCatchUp = try XCTUnwrap(SingAlongHandoff.nextSeek(
            live: 30.042, ready: 30.000, attempts: 1, previousDuration: 0.02, duration: 180
        ))
        XCTAssertGreaterThanOrEqual(retryCatchUp, 30.042 + SingAlongHandoff.localLookahead)
    }

    func testPrepareNextIsDeferredDuringSingAlongReplacementUntilSwapFinishes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "defer_a_orig.wav", channels: 2, seconds: 6)
        let accA = try makeWAVFile(in: dir, name: "defer_a_acc.wav", channels: 4, seconds: 6)
        let origB = try makeWAVFile(in: dir, name: "defer_b_orig.wav", channels: 2, seconds: 6)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongDeferPrepareNext.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A"), makeSong("B")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        var resolvedBWhileResolvingCurrent = false
        var resolvedBCount = 0
        player.configurePlayback(resolveResource: { id in
            if id == "B" {
                resolvedBCount += 1
                if player.resolvingResource {
                    resolvedBWhileResolvingCurrent = true
                }
                return PlaybackResource(url: origB, quality: "lossless", songID: id)
            }
            if player.resolvingResource && !player.isSingAlongEnabled {
                try await Task.sleep(for: .milliseconds(60))
            }
            return PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            if id == "A" {
                return PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                                        channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
            }
            return nil
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.25)
        await player.waitForResourceResolution()
        resolvedBWhileResolvingCurrent = false
        resolvedBCount = 0

        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.25)
        // Trigger prepareNext explicitly while sing-along exit replacement is in flight.
        player.prepareNext()
        await player.waitForResourceResolution()

        for _ in 0..<60 where resolvedBCount == 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertFalse(resolvedBWhileResolvingCurrent, "prepareNext must not preload/attach next track mid-replacement")
        XCTAssertGreaterThanOrEqual(resolvedBCount, 1, "prepareNext must resume once replacement completes")
    }

    func testFailedSingAlongReplacementPreservesOutgoingFinishCallback() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let shortOrig = try makeWAVFile(in: dir, name: "short_orig_finish.wav", channels: 2, seconds: 2)
        let missingAcc = dir.appendingPathComponent("missing_acc.wav")

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        var finishedCount = 0
        engine.onFinished = { finishedCount += 1 }
        engine.load(resource: PlaybackResource(url: shortOrig, quality: "lossless", songID: "A"),
                    next: nil, position: 0, autoplay: true)

        for _ in 0..<100 where !engine.isPlaybackConfirmed {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(engine.isPlaybackConfirmed)

        let badResource = PlaybackResource(
            url: missingAcc,
            quality: "exhigh",
            songID: "A",
            disablesAutoMix: true,
            channelMix: .fourChannelSingAlong(initialVocalLevel: 0.25)
        )
        do {
            try await engine.replaceResource(badResource, fadesTransition: true, shouldResume: { true })
            XCTFail("Replacing with a missing accompaniment file should fail")
        } catch {
            // Expected failure: outgoing sequence must remain aligned with backend.
        }

        for _ in 0..<160 where finishedCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(finishedCount, 1, "Outgoing track must still fire onFinished exactly once after a failed replacement")
        XCTAssertFalse(engine.isPlaying, "Playback state must stop cleanly when the outgoing track finishes")
    }

    func testInheritedSingAlongTrackSwitchSurvivesNetworkQualityInvalidation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "net_a_orig.wav", channels: 2, seconds: 4)
        let accA = try makeWAVFile(in: dir, name: "net_a_acc.wav", channels: 4, seconds: 4)
        let origB = try makeWAVFile(in: dir, name: "net_b_orig.wav", channels: 2, seconds: 4)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongNetSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A"), makeSong("B")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: id == "A" ? origA : origB, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            if id == "A" {
                return PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                                        channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
            }
            // Simulate a shared accompaniment probe invalidated by a Wi-Fi <-> Cellular quality switch
            // while the current track-switch playback task itself is still active.
            throw CancellationError()
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)

        player.select(1)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(player.current.id, "B")
        XCTAssertEqual(player.loadedResourceURL, origB, "Invalidated accompaniment probe during track switch must fall back to original track B")
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(engine.isPlaybackConfirmed)
        XCTAssertFalse(player.isSingAlongEnabled)
    }

    func testFastCloseThenReopenSingAlongFailureRestoresFullVocalOnActive4ChStream() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "reopen_orig.wav", channels: 2, seconds: 8)
        let accA = try makeWAVFile(in: dir, name: "reopen_acc.wav", channels: 4, seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongFastReopenFail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        var slowOriginalLoad = false
        var failNextAccompaniment = false
        var syncedStates: [Bool] = []
        player.configureSingAlongPresentation(StubPlaybackSingAlongPresenter(
            onSync: { enabled, _ in syncedStates.append(enabled) }
        ))

        player.configurePlayback(resolveResource: { id in
            if slowOriginalLoad {
                try await Task.sleep(for: .seconds(5))
            }
            return PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            if failNextAccompaniment {
                return nil
            }
            return PlaybackResource(url: accA, quality: "exhigh", songID: id, disablesAutoMix: true,
                                    channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        // 1. Enter 4-channel sing-along with low vocal level (0.2).
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()
        XCTAssertTrue(player.isSingAlongEnabled)

        // 2. Turn OFF sing-along while original lossless load is still slow, then immediately turn ON again and fail.
        slowOriginalLoad = true
        failNextAccompaniment = true
        player.applySingAlongInteraction(trackID: "A", isEnabled: false, vocalLevel: 0.2)
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.2)
        await player.waitForResourceResolution()

        // Wait for the smooth full-vocal restore ramp (~180ms) on the still-active 4-channel stream.
        for _ in 0..<60 {
            let level = await Task { @PlaybackAudioActor in backend.player.activeVocalLevel }.value ?? 0
            if level >= 0.99 { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let activeVocal = await Task { @PlaybackAudioActor in backend.player.activeVocalLevel }.value
        XCTAssertFalse(player.isSingAlongEnabled)
        XCTAssertEqual(syncedStates.last, false)
        XCTAssertEqual(player.singAlongVocalLevel, 0.2, accuracy: 0.001, "Remembered vocal level should be preserved")
        XCTAssertEqual(try XCTUnwrap(activeVocal), 1.0, accuracy: 0.01,
                       "Failed sing-along reopen while 4ch stream is still active must restore 100% vocal")
    }

    func testPlaybackSwapGateIsMutuallyExclusiveBetweenCommitAndTimeout() {
        let gateA = PlaybackSwapGate()
        XCTAssertTrue(gateA.tryCommit())
        XCTAssertTrue(gateA.isCommitted)
        XCTAssertFalse(gateA.tryTimeout())

        let gateB = PlaybackSwapGate()
        XCTAssertTrue(gateB.tryTimeout())
        XCTAssertFalse(gateB.isCommitted)
        XCTAssertFalse(gateB.tryCommit())
    }

    func testPausingWhileEnablingSingAlongReconcilesSwitchBackToOriginal() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "pause_cancel_orig.wav", channels: 2, seconds: 6)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        let suite = "SingAlongPauseCancel.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [makeSong("A")], currentIndex: 0, isPlaying: true, elapsed: 0,
                                     defaults: defaults, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }

        var syncedStates: [Bool] = []
        player.configureSingAlongPresentation(StubPlaybackSingAlongPresenter(
            onSync: { enabled, _ in syncedStates.append(enabled) }
        ))
        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: origA, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { _, _ in
            try await Task.sleep(for: .seconds(5))
            return nil
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.resolveCurrent(at: 0)
        await player.waitForResourceResolution()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Start enabling sing-along, then pause before accompaniment resolves.
        player.applySingAlongInteraction(trackID: "A", isEnabled: true, vocalLevel: 0.25)
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertTrue(player.isLoadingSingAlong)

        player.togglePlayback()
        for _ in 0..<50 where player.isSingAlongEnabled {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoadingSingAlong)
        XCTAssertFalse(player.isSingAlongEnabled, "Pausing while enabling sing-along must reconcile switch back to active 2ch original")
        XCTAssertEqual(syncedStates.last, false)

        // Resuming playback must continue the 2ch original with sing-along OFF.
        player.togglePlayback()
        for _ in 0..<100 where !engine.isPlaybackConfirmed || engine.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        let backendIsSingAlong = await Task { @PlaybackAudioActor in backend.currentResource?.isSingAlong == true }.value
        XCTAssertFalse(player.isSingAlongEnabled)
        XCTAssertFalse(backendIsSingAlong)
    }

    func testNeteaseMusicStoreProbeAccompanimentRetriesAutomaticallyOnNetworkQualityChange() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "ProbeNetRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let requestCount = Mutex(0)
        let firstRequestStarted = expectation(description: "First accompaniment request started")
        let session = NeteaseCapturedHandlerProtocol.session { _ in
            let current = requestCount.withLock { count -> Int in
                count += 1
                return count
            }
            if current == 1 {
                firstRequestStarted.fulfill()
                Thread.sleep(forTimeInterval: 0.25)
            }
            return #"{"code":200,"data":[{"id":12345,"url":"https://example.com/acc.flac","type":"flac","expi":1200,"level":"exhigh","accompany":true,"code":200}]}"#
        }
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: session, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let store = NeteaseMusicStore(client: client, directory: dir, defaults: defaults)
        let saved = NeteaseSavedSession(
            profile: NeteaseProfile(userID: 1, nickname: "Tester", avatarURL: nil),
            credential: try NeteaseCredential(musicU: "token", csrf: "csrf")
        )
        await store.activate(saved, refresh: false)
        store.wifiQuality = .lossless
        store.cellularQuality = .high
        store.updateNetworkType(isCellular: false)

        let probeTask = Task { @MainActor in
            try await store.probeAccompaniment(songID: 12345)
        }
        await fulfillment(of: [firstRequestStarted], timeout: 3.0)
        // Switch from Wi-Fi to Cellular mid-flight -> invalidates old-quality probe with .qualityChanged.
        store.updateNetworkType(isCellular: true)

        let stream = try await probeTask.value
        XCTAssertNotNil(stream, "probeAccompaniment must automatically retry with the new network quality instead of throwing CancellationError")
        XCTAssertGreaterThanOrEqual(requestCount.withLock { $0 }, 2)
    }

    func testSingAlongInteractionDuringAutoMixWindowAdvancesToIncomingTrack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let origA = try makeWAVFile(in: dir, name: "automix_a.wav", channels: 2, seconds: 6)
        let origB = try makeWAVFile(in: dir, name: "automix_b.wav", channels: 2, seconds: 6)
        let accB = try makeWAVFile(in: dir, name: "automix_b_acc.wav", channels: 4, seconds: 6)

        let songs = [makeSong("A"), makeSong("B")]
        let player = makePlayer(songs: songs, persistenceURL: dir.appendingPathComponent("playback.json"))
        defer { player.audio?.shutdown() }
        player.isSongTransitionEnabled = true
        player.songTransitionStyle = .autoMix
        player.configurePlayback(resolveResource: { id in
            PlaybackResource(url: id == "A" ? origA : origB, quality: "lossless", songID: id)
        }, resolveSingAlongResource: { id, vocalLevel in
            guard id == "B" else { return nil }
            return PlaybackResource(url: accB, quality: "exhigh", songID: id, disablesAutoMix: true,
                                    channelMix: .fourChannelSingAlong(initialVocalLevel: vocalLevel))
        }, persistenceURL: dir.appendingPathComponent("playback.json"))

        player.play(songs, startingAt: 0, from: "Test")
        await player.waitForResourceResolution()
        player.preparedEntry = player.occurrences[1].id
        let now = ProcessInfo.processInfo.systemUptime
        let handoff = AutoMixHandoff(
            startedAt: now,
            outgoingFraction: 0.5,
            incomingTimeline: PlaybackTimelineAnchor(baseElapsed: 1.2, hostTimestamp: now, rate: 1.0, duration: 6.0)
        )
        player.audio?.setAutoMixHandoffForTesting(handoff)
        XCTAssertEqual(player.activeAutoMixDestination?.index, 1, "Expected AutoMix handoff window to present incoming track B")

        // User taps sing-along on the displayed track B during the AutoMix window.
        player.applySingAlongInteraction(trackID: "B", isEnabled: true, vocalLevel: 0.3)
        await player.waitForResourceResolution()

        XCTAssertEqual(player.currentIndex, 1, "Tapping sing-along on AutoMix incoming track B must advance to track B")
        XCTAssertEqual(player.current.id, "B")
        XCTAssertTrue(player.isSingAlongEnabled)
        XCTAssertEqual(player.actualQuality, "exhigh")
        XCTAssertGreaterThanOrEqual(player.elapsed, 1.0)
    }

    // MARK: - Phase 3b: Sing-Along Replacement Sub-State Invariants

    func testSingAlongToggleAndMidReplacementSeekReturnAllBackendSubStatesToIdle() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let orig = try makeWAVFile(in: dir, name: "substate_orig.wav", channels: 2, seconds: 6)
        let acc = try makeWAVFile(in: dir, name: "substate_acc.wav", channels: 4, seconds: 6)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(
            resource: PlaybackResource(url: orig, quality: "lossless", songID: "sub-a"),
            next: nil,
            position: 0.2,
            autoplay: true
        )
        for _ in 0..<100 where !engine.isPlaybackConfirmed {
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(engine.isPlaybackConfirmed)

        // 1. Complete sing-along replacement and confirm all sub-states return to clean idle.
        let accResource = PlaybackResource(
            url: acc,
            quality: "exhigh",
            songID: "sub-a",
            disablesAutoMix: true,
            channelMix: .fourChannelSingAlong(initialVocalLevel: 0.25)
        )
        try await engine.replaceResource(accResource, fadesTransition: true, shouldResume: { true })

        let afterEnter = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Float, Bool) in
            (
                backend.deckReplacementState.isIdle,
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.player.volume,
                backend.currentResource?.isSingAlong == true
            )
        }.value
        XCTAssertTrue(afterEnter.0, "DeckReplacementState must return to idle after sing-along commit")
        XCTAssertTrue(afterEnter.1, "TransitionPhase must be idle after sing-along commit")
        XCTAssertTrue(afterEnter.2, "OutputHoldState must be idle after sing-along commit")
        XCTAssertEqual(afterEnter.3, 1.0, accuracy: 0.001)
        XCTAssertTrue(afterEnter.4)

        // 2. Mid-replacement seek while exiting sing-along must leave no active candidate or leaked flags.
        let origResource = PlaybackResource(url: orig, quality: "lossless", songID: "sub-a")
        let exitResult = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool, Float) in
            let replaceTask = Task { @PlaybackAudioActor in
                try await backend.replaceResource(
                    resource: origResource,
                    expectedGeneration: 2,
                    nextGeneration: 3,
                    sequence: 99,
                    fallbackElapsed: 0.5,
                    fadesTransition: true,
                    onSwapped: { _ in true }
                )
            }
            for _ in 0..<200 where !backend.deckReplacementState.isActive {
                try? await Task.sleep(for: .milliseconds(2))
            }
            let sawActive = backend.deckReplacementState.isActive
            backend.seek(to: 2.0, generation: 2, sequence: 100)
            _ = try? await replaceTask.value
            return (
                sawActive,
                backend.deckReplacementState.isIdle,
                backend.transitionPhase.isIdle,
                backend.outputHoldState.isIdle,
                backend.player.volume
            )
        }.value
        XCTAssertTrue(exitResult.0, "Expected replacement candidate to be active before mid-replacement seek")
        XCTAssertTrue(exitResult.1, "DeckReplacementState must return to idle after mid-replacement seek")
        XCTAssertTrue(exitResult.2, "TransitionPhase must remain idle after mid-replacement seek")
        XCTAssertTrue(exitResult.3, "OutputHoldState must remain idle after mid-replacement seek")
        XCTAssertEqual(exitResult.4, 1.0, accuracy: 0.001)

        // 3. Starting full-vocal restore and stopping clears active vocal restore task cleanly.
        let afterStop = await Task { @PlaybackAudioActor () -> (Bool, Bool, Bool, Bool) in
            backend.restoreFullVocalOnActiveStream(vocalSequence: 101)
            let hadRestore = backend.deckReplacementState.hasActiveVocalRestore
            backend.stop(generation: 2, sequence: 102)
            return (
                hadRestore,
                !backend.deckReplacementState.hasActiveVocalRestore,
                backend.deckReplacementState.isIdle && backend.transitionPhase.isIdle && backend.outputHoldState.isIdle,
                backend.lastReplacementAbortReason == .none
            )
        }.value
        XCTAssertTrue(afterStop.0, "Expected active vocal restore task before stop")
        XCTAssertTrue(afterStop.1, "Stopping playback must cancel and clear vocal restore task")
        XCTAssertTrue(afterStop.2, "Stopping playback must reset all three sub-state machines to idle")
        XCTAssertTrue(afterStop.3, "Stopping playback must reset lastReplacementAbortReason to .none")
    }
}
