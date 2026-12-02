import XCTest
import AVFoundation
import Synchronization
@testable import NeoMusic
@testable import FrontAMPlayer

@MainActor
final class OnlinePlaybackTests: XCTestCase {
    func testRestoredPausedOnlineQueueRemainsQuietWhileAccountRestores() async {
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let file = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: file) }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: file)
        let saved = NowPlayingModel.SavedQueue(ids: ["netease:12:34"], index: 0, elapsed: 42,
                                               repeatMode: .off, shuffled: false)
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(saved)))
        model.invalidateOnlinePlayback(ownerID: nil)
        model.reconcileAvailability(songs: [])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.elapsed, 42)
        XCTAssertEqual(model.unavailableIDs, ["netease:12:34"])
        model.restoreOnlineIdentity(ownerID: "12")
        model.reconcileAvailability(songs: [song("netease:12:34")])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        await model.flushQueuePersistence()
    }

    func testSnapshotWaitsOnlyForOwnerAndPlaysByStableIdentityWithoutCatalog() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var track = song("netease:12:34")
        track.duration = 215
        track.artworkURL = URL(fileURLWithPath: "/tmp/saved-cover.image")
        track.artwork = .file(track.artworkURL!)
        let entries = [UUID(), UUID()]
        let state = NowPlayingModel.SavedQueue(ids: [track.id, track.id], index: 1, elapsed: 42,
            repeatMode: .one, shuffled: true, entryIDs: entries, songs: [PlaybackSongSnapshot(track)])
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        var requested: [String] = []
        model.configurePlayback(resolveResource: { id in
            requested.append(id)
            throw URLError(.notConnectedToInternet)
        }, persistenceURL: url)
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(state)))
        XCTAssertNotEqual(model.current.title, track.title)
        XCTAssertNil(model.current.artworkURL)
        XCTAssertEqual(model.unavailableIDs, [track.id])
        model.invalidateOnlinePlayback(ownerID: nil)
        await model.flushQueuePersistence()
        let whileRestoring = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(whileRestoring.songs?.first?.title, track.title, "Initial content activation must preserve pending snapshots")
        model.restoreOnlineIdentity(ownerID: "12")
        XCTAssertEqual(model.current.title, track.title)
        XCTAssertEqual(model.current.artworkURL, track.artworkURL)
        XCTAssertEqual(model.duration, 215)
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.elapsed, 42)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.hasAudioEngine)
        XCTAssertTrue(requested.isEmpty)
        model.reconcileAvailability(songs: [])
        XCTAssertEqual(model.current.title, track.title)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        model.togglePlayback()
        await model.waitForResourceResolution()
        XCTAssertEqual(requested, [track.id])
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 42)
        await model.flushQueuePersistence()
    }

    func testPendingAccountRecoveryDoesNotInterruptNewLocalQueueOrRestoreOldOnlineSong() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioURL = directory.appendingPathComponent("local.wav")
        try PlayerTestFixtures.silentAudio(at: audioURL, seconds: 10)
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        let requested = expectation(description: "Local resolution started")
        var resolution: CheckedContinuation<PlaybackResource, Error>?
        model.configurePlayback(resolveResource: { _ in
            try await withCheckedThrowingContinuation { continuation in
                resolution = continuation
                requested.fulfill()
            }
        }, persistenceURL: directory.appendingPathComponent("queue.json"))
        let online = song("netease:12:34")
        let saved = NowPlayingModel.SavedQueue(ids: [online.id], index: 0, elapsed: 42,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(online)])
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(saved)))
        let local = song("local.wav")
        model.play([local], from: "Local album", shuffled: false)
        await fulfillment(of: [requested], timeout: 2)
        XCTAssertTrue(model.isLoading)
        model.restoreOnlineIdentity(ownerID: "12")
        resolution?.resume(returning: PlaybackResource(url: audioURL))
        await model.waitForResourceResolution()
        for _ in 0..<40 where model.isLoading {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(model.queue.map(\.id), [local.id])
        XCTAssertEqual(model.current.title, local.title)
        XCTAssertFalse(model.isLoading)
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.hasAudioEngine)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testResolvedOwnerRejectsOtherAccountSnapshotsAndLateMetadata() async throws {
        for owner in [nil, "99"] as [String?] {
            let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            let local = song("local.flac")
            let online = song("netease:12:34")
            let state = NowPlayingModel.SavedQueue(ids: [local.id, online.id], index: 1, elapsed: 10,
                repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(local), PlaybackSongSnapshot(online)])
            let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
            defer { model.shutdownPlayback() }
            var requested = false
            model.configurePlayback(resolveResource: { _ in requested = true; throw URLError(.badURL) }, persistenceURL: url)
            XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(state)))
            model.restoreOnlineIdentity(ownerID: owner)
            model.reconcileAvailability(songs: [local, online])
            model.updateArtwork([online.id: .init(id: online.id, title: online.title, artist: online.artist,
                album: online.album, albumArtist: online.albumArtist, trackNumber: 1, artwork: .favorites)])
            XCTAssertEqual(model.queue[0].title, local.title)
            XCTAssertEqual(model.current.title, "在线歌曲不可用")
            XCTAssertEqual(model.current.artwork, .missing)
            XCTAssertEqual(model.unavailableIDs, [online.id])
            model.togglePlayback()
            await model.waitForResourceResolution()
            XCTAssertFalse(requested)
            XCTAssertFalse(model.hasAudioEngine)
            await model.flushQueuePersistence()
            let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.songs?.first { $0.id == online.id }?.title, "在线歌曲不可用")
            model.restoreOnlineIdentity(ownerID: "12")
            XCTAssertEqual(model.current.title, "在线歌曲不可用", "Switching back must not resurrect cleared private metadata")
            await model.flushQueuePersistence()
        }
    }

    func testIdentityResolvedBeforeQueueRestoreUsesMatchingSnapshot() {
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.restoreOnlineIdentity(ownerID: "12")
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let track = song("netease:12:34")
        let saved = NowPlayingModel.SavedQueue(ids: [track.id], index: 0, elapsed: 14,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(track)])
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(saved)))
        XCTAssertEqual(model.current.title, track.title)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertFalse(model.hasAudioEngine)
    }

    func testSnapshotSourceTitleIsHiddenUntilMatchingOwnerAndClearedOnSwitch() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let local = song("downloaded.flac")
        let state = NowPlayingModel.SavedQueue(ids: [local.id], index: 0, elapsed: 10,
            repeatMode: .off, shuffled: false, source: "Private search", sourceOwnerID: "12",
            songs: [PlaybackSongSnapshot(local)])
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(state)))
        XCTAssertNil(model.playbackSourceTitle)
        model.invalidateOnlinePlayback(ownerID: nil)
        model.restoreOnlineIdentity(ownerID: "12")
        XCTAssertEqual(model.playbackSourceTitle, "Private search")

        model.invalidateOnlinePlayback(ownerID: "99")
        XCTAssertNil(model.playbackSourceTitle)
        XCTAssertEqual(model.current.id, local.id)
        await model.flushQueuePersistence()
        let saved = try XCTUnwrap(PlaybackQueuePersistence.load(from: url))
        XCTAssertNil(saved.source)
        XCTAssertNil(saved.sourceOwnerID)
        model.restoreOnlineIdentity(ownerID: "12")
        XCTAssertNil(model.playbackSourceTitle)
    }

    func testExplicitLocalSourceRestoresAfterTrackIdentityRemap() {
        let online = song("netease:12:34")
        let local = song("downloaded")
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        model.configureOfflineSongs { $0 == online.id ? local : nil }
        let state = NowPlayingModel.SavedQueue(ids: [online.id], index: 0, elapsed: 10,
            repeatMode: .off, shuffled: false, source: "Downloads", sourceIsLocal: true,
            songs: [PlaybackSongSnapshot(online)])
        XCTAssertTrue(model.restoreQueue(songs: [local], restoredState: .success(state)))
        XCTAssertEqual(model.playbackSourceTitle, "Downloads")
        model.restoreOnlineIdentity(ownerID: "99")
        XCTAssertEqual(model.playbackSourceTitle, "Downloads")
    }

    func testOwnedPendingPlayCannotStartAfterSwitchAndLocalPendingPlaySurvives() {
        let local = song("local"), manual = song("manual"), downloaded = song("downloaded")
        let model = NowPlayingModel(queue: [local], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.restoreOnlineIdentity(ownerID: "12")
        model.appendLater([manual])
        var confirmations = 0
        model.requestPlay([downloaded], from: "Private search", shuffled: false, sourceOwnerID: "12",
                          givesFeedback: false, onStarted: { confirmations += 1 })
        let stale = model.pendingPlay
        XCTAssertNotNil(stale)

        model.restoreOnlineIdentity(ownerID: "99")
        XCTAssertNil(model.pendingPlay)
        model.pendingPlay = stale
        model.confirmPendingPlay()
        XCTAssertEqual(confirmations, 0)
        XCTAssertEqual(model.queue.map(\.id), [local.id, manual.id])

        model.requestPlay([local], from: "Local album", shuffled: false, givesFeedback: false)
        model.restoreOnlineIdentity(ownerID: nil)
        XCTAssertNotNil(model.pendingPlay)
        model.confirmPendingPlay()
        XCTAssertEqual(model.playbackSourceTitle, "Local album")
        XCTAssertEqual(model.queue.map(\.id), [local.id])
    }

    func testLogoutInterruptingOnlinePlaybackReportsReason() {
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0, isPlaying: true)
        model.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.errorMessage, "请登录原账号后重试")
        XCTAssertEqual(model.unavailableIDs, ["netease:12:34"])
    }

    func testSuccessfulQualityReloadPreservesProgressAndPlaybackIntent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("quality.wav")
        try PlayerTestFixtures.silentAudio(at: url, seconds: 12)
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveResource: { _ in PlaybackResource(url: url, quality: "lossless") },
                                persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent(at: 2)
        await model.waitForResourceResolution()
        for playing in [true, false, true] {
            if model.isPlaying != playing { model.togglePlayback() }
            let position = model.elapsed
            model.reloadCurrentResource()
            await model.waitForResourceResolution()
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.isPlaying, playing)
            XCTAssertEqual(model.elapsed, position, accuracy: 0.6)
            XCTAssertEqual(model.actualQuality, "lossless")
        }
        await model.flushQueuePersistence()
    }

    private func song(_ id: String) -> LibrarySongItem {
        .init(id: id, title: "Private title", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
    }

    func testQueueChangeAndSignOutDiscardLatePreloadWhileLocalAudioContinues() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("current.wav"), seconds: 12)
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        let a = song("local"), b = song("netease:12:2"), c = song("netease:12:3")
        let requestedB = expectation(description: "original next")
        let requestedC = expectation(description: "replacement next")
        var pending: [String: CheckedContinuation<PlaybackResource, Never>] = [:]
        var requests: [String] = []
        model.configurePlayback(resolveResource: { id in
            requests.append(id)
            if id == a.id { return PlaybackResource(url: file) }
            return await withCheckedContinuation { reply in
                pending[id] = reply
                (id == b.id ? requestedB : requestedC).fulfill()
            }
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.restoreOnlineIdentity(ownerID: "12")
        model.repeatMode = .off
        model.play([a, b], from: "test", shuffled: false)
        await fulfillment(of: [requestedB], timeout: 4)
        model.appendLater([a])
        model.insertNext([c])
        await fulfillment(of: [requestedC], timeout: 4)
        pending.removeValue(forKey: b.id)?.resume(returning: PlaybackResource(url: file))
        model.restoreOnlineIdentity(ownerID: nil)
        pending.removeValue(forKey: c.id)?.resume(returning: PlaybackResource(url: file))
        let before = model.elapsed
        try await Task.sleep(for: .milliseconds(300))
        let standby = await engine.debugBackendState(prepared: true)
        XCTAssertNil(standby.itemID)
        XCTAssertEqual(requests, [a.id, b.id, c.id])
        XCTAssertEqual(model.current.id, a.id)
        XCTAssertGreaterThan(model.elapsed, before)
        XCTAssertTrue(model.isPlaying)
        XCTAssertNil(model.errorMessage)
    }

    func testFailedOrExpiredPreloadRetriesOnlyWhenSelected() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("current.wav"), seconds: 10)
        defer { try? FileManager.default.removeItem(at: root) }
        for expires in [false, true] {
            let engine = LocalPlaybackEngine()
            let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
            defer { model.shutdownPlayback() }
            let a = song("local"), b = song("netease:12:2")
            let requested = expectation(description: "next resource requested")
            var nextRequests = 0
            model.configurePlayback(resolveResource: { id in
                if id == b.id {
                    nextRequests += 1
                    if nextRequests == 1 {
                        requested.fulfill()
                        if expires { return PlaybackResource(url: file, expiresAt: .distantPast) }
                        throw URLError(.notConnectedToInternet)
                    }
                }
                return PlaybackResource(url: file, quality: id)
            }, persistenceURL: root.appendingPathComponent("queue.json"))
            model.restoreOnlineIdentity(ownerID: "12")
            model.repeatMode = .off
            model.play([a, b], from: "test", shuffled: false)
            await fulfillment(of: [requested], timeout: 4)
            model.prepareNext()
            XCTAssertTrue(model.isPlaying)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(nextRequests, 1)
            model.skipForward()
            await model.waitForResourceResolution()
            XCTAssertEqual(nextRequests, 2)
            XCTAssertEqual(model.actualQuality, b.id)
        }
    }

    func testLogoutRetainsQueueReferencesAndClearsOnlineMetadata() {
        let model = NowPlayingModel(queue: [song("local.flac"), song("netease:12:34")], currentIndex: 0, isPlaying: false)
        let entries = model.entryIDs
        model.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertEqual(model.queue.map(\.id), ["local.flac", "netease:12:34"])
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.queue[0].title, "Private title")
        XCTAssertEqual(model.queue[1].title, "在线歌曲不可用")
        XCTAssertTrue(model.unavailableIDs.contains("netease:12:34"))
    }

    func testTranslationSharesOriginalLineAndRespectsIndependentOffsets() async throws {
        let value = try await LyricsDocument.onlineLyrics(original: "[offset:+1000]\n[00:03.00]Original",
                                                         translation: "[offset:-500]\n[00:01.50]译文")
        XCTAssertEqual(value.lines.count, 1)
        XCTAssertEqual(value.lines.first?.time, 2)
        XCTAssertEqual(value.lines.first?.text, "Original")
        XCTAssertEqual(value.lines.first?.translation, "译文")
    }

    func testOnlineLyricsRecognizesEmbeddedBilingualLinesAndMinorTimestampRounding() async throws {
        let embedded = try await LyricsDocument.onlineLyrics(
            original: """
            [00:01.081] 鮮やかなる色彩の
            [00:01.081] 那绚烂夺目的色彩
            [00:05.145] その意味など 君はもう Can’t know
            [00:05.145] 其所蕴藏的真意 你已无从知晓
            """,
            translation: ""
        )
        XCTAssertEqual(embedded.source, "网易云音乐")
        XCTAssertEqual(embedded.lines.map(\.text), ["鮮やかなる色彩の", "その意味など 君はもう Can’t know"])
        XCTAssertEqual(embedded.lines.map(\.translation), ["那绚烂夺目的色彩", "其所蕴藏的真意 你已无从知晓"])

        let rounded = try await LyricsDocument.onlineLyrics(
            original: """
            [00:01.081] 鮮やかなる色彩の
            [00:41.098]
            [00:41.181] まだ潜む
            """,
            translation: """
            [00:01:08] 那绚烂夺目的色彩
            [00:41.18] 仍潜藏着
            """
        )
        XCTAssertEqual(rounded.lines.map(\.text), ["鮮やかなる色彩の", "", "まだ潜む"])
        XCTAssertEqual(rounded.lines.map(\.translation), ["那绚烂夺目的色彩", "", "仍潜藏着"])
    }

    func testLateResolutionAfterLogoutCannotStartAudio() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let started = expectation(description: "resolver started")
        var reply: CheckedContinuation<PlaybackResource, Never>?
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0)
        model.configurePlayback(resolveResource: { _ in
            await withCheckedContinuation { continuation in reply = continuation; started.fulfill() }
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await fulfillment(of: [started], timeout: 2)
        let completion = Task { await model.waitForResourceResolution() }
        await Task.yield()
        model.invalidateOnlinePlayback(ownerID: nil)
        reply?.resume(returning: PlaybackResource(url: URL(fileURLWithPath: "/missing.wav"), quality: "lossless"))
        await completion.value
        XCTAssertFalse(model.hasAudioEngine)
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.actualQuality)
        XCTAssertEqual(model.current.title, "在线歌曲不可用")
        model.shutdownPlayback()
        await model.flushQueuePersistence()
    }

    func testMissingSourceDetailDoesNotStopPlaybackOrAlert() {
        var track = song("netease:12:34")
        track.unavailabilityReason = "暂无完整音源"
        let model = NowPlayingModel(queue: [track], currentIndex: 0, isPlaying: true)
        defer { model.shutdownPlayback() }
        model.restoreOnlineIdentity(ownerID: "12")
        model.reconcileAvailability(songs: [track])
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPlaying)
        XCTAssertFalse(model.unavailableIDs.contains(track.id))
    }

    func testReloadFailureKeepsLoadedItemAndProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("audio.wav")
        try PlayerTestFixtures.silentAudio(at: url, seconds: 4)
        let shouldFail = Mutex(false)
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveResource: { _ in
            if shouldFail.withLock({ $0 }) { throw URLError(.notConnectedToInternet) }
            return PlaybackResource(url: url, quality: "lossless")
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent(at: 1)
        await model.waitForResourceResolution()
        let progress = model.elapsed
        shouldFail.withLock { $0 = true }
        var replacementFailure: String?
        model.reloadCurrentResource { replacementFailure = $0 }
        await model.waitForResourceResolution()
        XCTAssertTrue(model.hasAudioEngine)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertEqual(model.elapsed, progress, accuracy: 0.1)
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(replacementFailure, URLError(.notConnectedToInternet).localizedDescription)
        await model.flushQueuePersistence()
    }

    func testQualityChangeRestartsAnInitialOnlineResolutionAndRejectsItsLateResult() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("initial.wav"), seconds: 12)
        defer { try? FileManager.default.removeItem(at: root) }
        let resolving = expectation(description: "initial resolver started")
        let firstReturned = expectation(description: "initial resolver returned late")
        var initialReply: CheckedContinuation<PlaybackResource, Never>?
        var requests = 0
        let track = song("netease:12:34")
        let model = NowPlayingModel(queue: [track], currentIndex: 0, isPlaying: false)
        defer {
            initialReply?.resume(returning: PlaybackResource(url: url, quality: "standard"))
            model.shutdownPlayback()
        }
        model.repeatMode = .off
        model.configurePlayback(resolveResource: { _ in
            requests += 1
            guard requests == 1 else { return PlaybackResource(url: url, quality: "lossless") }
            let resource = await withCheckedContinuation { continuation in
                initialReply = continuation
                resolving.fulfill()
            }
            firstReturned.fulfill()
            return resource
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent(at: 2)
        await fulfillment(of: [resolving], timeout: 2)

        model.elapsed = 3
        model.reloadCurrentResource()
        await model.waitForResourceResolution()
        let stale = initialReply
        initialReply = nil
        stale?.resume(returning: PlaybackResource(url: url, quality: "standard"))
        await fulfillment(of: [firstReturned], timeout: 2)

        XCTAssertEqual(requests, 2)
        XCTAssertEqual(model.current.id, track.id)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertEqual(model.elapsed, 3, accuracy: 0.1)
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testResolutionFailureStopsAtCurrentSong() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("netease:12:34"), song("local.flac")], currentIndex: 0)
        model.configurePlayback(resolveResource: { _ in throw URLError(.notConnectedToInternet) }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(model.currentIndex, 0)
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotNil(model.errorMessage)
        model.shutdownPlayback()
        await model.flushQueuePersistence()
    }

    func testSameTrackReloadKeepsClockAndLyricsMovingWhileResolverWaits() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("seek.wav"), seconds: 12)
        defer { try? FileManager.default.removeItem(at: root) }
        let resolving = expectation(description: "replacement resolver started")
        var reply: CheckedContinuation<PlaybackResource, Never>?
        var requests = 0
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0, isPlaying: true)
        defer {
            reply?.resume(returning: PlaybackResource(url: url, quality: "lossless"))
            model.shutdownPlayback()
        }
        model.configurePlayback(resolveResource: { _ in
            requests += 1
            if requests == 1 { return PlaybackResource(url: url, quality: "exhigh") }
            return await withCheckedContinuation { continuation in
                reply = continuation
                resolving.fulfill()
            }
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent(at: 2)
        await model.waitForResourceResolution()
        try await waitForSeekState { !model.isLoading && model.elapsed > 2.1 }
        let initial = model.elapsed
        let lyrics = LyricsDocument(lines: [
            .init(id: 0, time: 0, text: "first"),
            .init(id: 1, time: initial + 0.3, text: "second")
        ])
        let presentation = PlayerState(model: model)
        XCTAssertEqual(lyrics.activeLine(at: presentation.progress), 0)
        model.reloadCurrentResource()
        await fulfillment(of: [resolving], timeout: 2)
        try await waitForSeekState { model.elapsed > initial + 0.5 }
        XCTAssertTrue(model.isLoading)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(lyrics.activeLine(at: presentation.progress), 1)
        model.togglePlayback()
        let paused = model.elapsed
        let completion = reply
        reply = nil
        completion?.resume(returning: PlaybackResource(url: url, quality: "lossless"))
        await model.waitForResourceResolution()
        try await waitForSeekState { !model.isLoading }
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.elapsed, paused, accuracy: 0.002)
        await model.flushQueuePersistence()
    }

    func testSeekDuringInitialResolutionUsesLatestPositionAndPersistsIt() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("seek.wav"), seconds: 12)
        defer { try? FileManager.default.removeItem(at: root) }
        let resolving = expectation(description: "initial resolver started")
        var reply: CheckedContinuation<PlaybackResource, Never>?
        let stateURL = root.appendingPathComponent("queue.json")
        let model = NowPlayingModel(queue: [song("netease:12:34")], currentIndex: 0, isPlaying: false)
        defer {
            reply?.resume(returning: PlaybackResource(url: url, quality: "lossless"))
            model.shutdownPlayback()
        }
        model.configurePlayback(resolveResource: { _ in
            await withCheckedContinuation { continuation in
                reply = continuation
                resolving.fulfill()
            }
        }, persistenceURL: stateURL)
        model.startCurrent(at: 2)
        await fulfillment(of: [resolving], timeout: 2)
        XCTAssertEqual(model.elapsed, 2)
        model.elapsed = 6.375
        let completion = reply
        reply = nil
        completion?.resume(returning: PlaybackResource(url: url, quality: "lossless"))
        await model.waitForResourceResolution()
        try await waitForSeekState { !model.isLoading }
        let engine = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "_audio" }?.value as? LocalPlaybackEngine)
        let backendState = await engine.debugBackendState()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.elapsed, 6.375, accuracy: 0.002)
        XCTAssertEqual((backendState.currentPlaybackTime ?? 0), 6.375, accuracy: 0.002)
        await model.flushQueuePersistence()
        let saved = try XCTUnwrap(PlaybackQueuePersistence.load(from: stateURL))
        XCTAssertEqual(saved.elapsed, 6.375, accuracy: 0.002)
    }

    private func waitForSeekState(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for native playback state")
        throw CancellationError()
    }
}
