import XCTest
import FrontAMCore
import AVFoundation
import MediaPlayer
import UIKit
@testable import NeoMusic

@MainActor
final class PlaybackTests: XCTestCase {
    func song(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
    }

    func testPlayerPresentationReusesProvidersAndForwardsCurrentArtworkAction() {
        let popup = PlayerPresentationCache()
        let full = PlayerPresentationCache()
        let actions = PlayerTestFixtures.actions()
        let library = PlayerTestFixtures.library()
        var calls: [String] = []
        let old = ArtworkLoadAction(handler: { _ in XCTFail("Stale action") })
        let current = ArtworkLoadAction(handler: { calls.append($0) })
        let mini = popup.popupArtwork(old)
        let services = full.fullScreen(actions: actions, library: library, loadArtwork: old)
        XCTAssertTrue(mini === popup.popupArtwork(current))
        XCTAssertTrue(services === full.fullScreen(actions: actions, library: library, loadArtwork: current))
        mini.prepare("mini")
        services.artwork.prepare("full")
        XCTAssertEqual(calls, ["mini", "full"])
        let next = full.fullScreen(actions: actions, library: PlayerTestFixtures.library(), loadArtwork: current)
        XCTAssertFalse(services === next)
        XCTAssertFalse(next === full.fullScreen(actions: PlayerTestFixtures.actions(),
                                                library: library, loadArtwork: current))
    }

    func testBackdropPreheatSharesWorkWithVisibleRequests() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(PlayerTestFixtures.artwork().pngData()).write(to: url)
        let color = AlbumArtworkBackdrop(red: 0.2, green: 0.4, blue: 0.6)
        var decodes = 0
        let provider = NeoMusicArtworkProvider { _ in
            decodes += 1
            await Task.yield()
            return color
        }
        let image = await provider.load(url, pixels: 256)
        XCTAssertNotNil(image)
        async let first = provider.loadBackdrop(for: url)
        async let second = provider.loadBackdrop(for: url)
        let results = await [first, second]
        XCTAssertEqual(results, [color, color])
        XCTAssertEqual(provider.cachedBackdrop(for: .file(url)), color)
        XCTAssertEqual(decodes, 1)
    }

    func testFailedBackdropCanRetry() async {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var attempts = 0
        let provider = NeoMusicArtworkProvider { _ in
            attempts += 1
            return attempts == 1 ? nil : AlbumArtworkBackdrop(red: 0.2, green: 0.4, blue: 0.6)
        }
        let first = await provider.loadBackdrop(for: url)
        let second = await provider.loadBackdrop(for: url)
        XCTAssertNil(first)
        XCTAssertNotNil(second)
        XCTAssertEqual(attempts, 2)
    }

    func testMusicPickerRecentPlaysUseLatestConfirmedOccurrenceAndActiveAccount() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("history.wav"), seconds: 10)
        let host = AppContainer()
        let player = host.player
        let picker = host.musicPickerSource
        defer { player.shutdownPlayback() }
        player.configurePlayback(resolveURL: { $0 == "missing" ? nil : audio },
                                 persistenceURL: directory.appendingPathComponent("queue.json"))
        func confirm(_ id: String) async throws {
            player.play([song(id)], from: "Album", shuffled: false)
            try await waitForTrackHistory { picker.recentlyPlayed().first?.id == id }
        }
        XCTAssertTrue(picker.recentlyPlayed().isEmpty)
        player.restoreOnlineIdentity(ownerID: "42")
        let online = "netease:42:7"
        try await confirm("local")
        try await confirm(online)
        try await confirm("local")
        XCTAssertEqual(picker.recentlyPlayed().map(\.id), ["local", online])
        player.play([song("missing")], from: "Album", shuffled: false)
        XCTAssertEqual(picker.recentlyPlayed().map(\.id), ["local", online])
        player.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertEqual(picker.recentlyPlayed().map(\.id), ["local"])
        player.restoreOnlineIdentity(ownerID: "43")
        try await confirm("netease:43:7")
        XCTAssertEqual(picker.recentlyPlayed().map(\.id), ["netease:43:7", "local"])
        await player.flushQueuePersistence()
    }

    func testTrackHistoryRecordsConfirmedOccurrencesAndReplaysWithoutReplacingUpcomingQueue() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("history.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }
        player.configurePlayback(resolveURL: { $0 == "missing" ? nil : url },
                                 persistenceURL: directory.appendingPathComponent("queue.json"))
        player.play([song("a"), song("a"), song("b"), song("missing")], from: "Album", shuffled: false)
        try await waitForTrackHistory { engine.isPlaybackConfirmed }
        XCTAssertTrue(player.playbackHistory.isEmpty)

        player.togglePlayback()
        player.togglePlayback()
        try await waitForTrackHistory { engine.isPlaybackConfirmed }
        player.skipForward()
        try await waitForTrackHistory { player.currentIndex == 1 && engine.isPlaybackConfirmed }
        player.skipForward()
        try await waitForTrackHistory { player.currentIndex == 2 && engine.isPlaybackConfirmed }

        let history = player.playbackHistory
        XCTAssertEqual(history.map(\.song.id), ["a", "a"])
        XCTAssertEqual(history.map(\.song.title), ["a", "a"])
        XCTAssertEqual(Set(history.map(\.id)).count, 2)
        let first = try XCTUnwrap(history.first)
        let upcoming = Array(player.entryIDs.dropFirst(player.currentIndex + 1))
        player.playFromHistory(first.id)
        XCTAssertFalse(player.hasUserQueuedUpcoming, "Playing from History must not mark the track as a pending user-queued item")
        try await waitForTrackHistory { player.current.id == "a" && engine.isPlaybackConfirmed }
        XCTAssertEqual(Array(player.entryIDs.dropFirst(player.currentIndex + 1)), upcoming)
        XCTAssertEqual(player.playbackHistory.map(\.song.id), ["a", "a", "b"])
        player.skipForward()
        XCTAssertEqual(player.current.id, "missing")
        player.select(player.currentIndex - 1)
        XCTAssertEqual(player.playbackHistory.map(\.song.id), ["a", "a", "b"],
                       "Returning to the last confirmed entry after an unconfirmed switch must not duplicate it in History")
        player.togglePlayback()
        try await waitForTrackHistory { engine.isPlaybackConfirmed }

        var updatedArtwork = song("a")
        let coverFile = directory.appendingPathComponent("history-cover.png")
        updatedArtwork.artwork = .file(coverFile)
        updatedArtwork.artworkURL = coverFile
        player.updateArtwork(["a": updatedArtwork])
        XCTAssertEqual(player.playbackHistory.first?.song.artworkURL, coverFile,
                       "History entries must receive live artwork updates")

        player.clearPlaybackHistory()
        player.togglePlayback()
        player.togglePlayback()
        try await waitForTrackHistory { engine.isPlaybackConfirmed }
        player.skipForward()
        XCTAssertEqual(player.current.id, "missing")
        XCTAssertNotNil(player.errorMessage)
        XCTAssertTrue(player.playbackHistory.isEmpty)
        player.playFromHistory(first.id)
        XCTAssertEqual(player.current.id, "missing")
        player.select(0)
        player.togglePlayback()
        try await waitForTrackHistory { engine.isPlaybackConfirmed }
        XCTAssertTrue(player.playbackHistory.isEmpty, "The failed track must leave no history row")
        await player.flushQueuePersistence()
    }

    func testTrackHistoryClearAndReplayRespectOnlineAccountScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("history.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }
        player.configurePlayback(resolveURL: { _ in url }, persistenceURL: directory.appendingPathComponent("queue.json"))

        func play(_ id: String) async throws {
            player.play([song(id)], from: "Album", shuffled: false)
            try await waitForTrackHistory { engine.isPlaybackConfirmed }
        }

        let firstOwnerSong = OnlineSongIdentity.format(owner: 42, song: 1)
        let secondOwnerSong = OnlineSongIdentity.format(owner: 43, song: 1)
        player.restoreOnlineIdentity(ownerID: "42")
        try await play(firstOwnerSong)
        try await play("local")
        let firstOwnerEvent = try XCTUnwrap(player.playbackHistory.first)
        XCTAssertEqual(firstOwnerEvent.song.id, firstOwnerSong)

        player.invalidateOnlinePlayback(ownerID: nil)
        try await play("another-local")
        XCTAssertEqual(player.playbackHistory.map(\.song.id), ["local"])
        player.playFromHistory(firstOwnerEvent.id)
        XCTAssertEqual(player.current.id, "another-local")

        player.restoreOnlineIdentity(ownerID: "43")
        try await play(secondOwnerSong)
        try await play("current-local")
        XCTAssertEqual(player.playbackHistory.map(\.song.id), ["local", "another-local", secondOwnerSong])
        player.clearPlaybackHistory()
        XCTAssertTrue(player.playbackHistory.isEmpty)
        player.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(player.playbackHistory.map(\.id), [firstOwnerEvent.id])
        await player.flushQueuePersistence()
    }

    func testPreviousDoesNotReuseHistoryOfAnUnplayedDuplicateOccurrence() {
        let history = NowPlayingHistory()
        let first = UUID(), duplicate = UUID(), following = UUID()
        history.record(song("a"), generation: 1, entry: first, owner: nil)
        history.record(song("b"), generation: 2, entry: following, owner: nil)

        history.returnToPrevious(generation: 2, entry: following, targetEntry: duplicate, owner: nil)
        history.carryRecording(for: duplicate, to: 3)
        history.record(song("a"), generation: 3, entry: duplicate, owner: nil)

        XCTAssertEqual(history.visible(owner: nil, generation: 3, entry: duplicate).map(\.entryID), [first])
        XCTAssertEqual(history.visible(owner: nil, generation: 4, entry: following).map(\.entryID), [first, duplicate])
    }

    func testOfflinePlaylistHistoryUsesTheDownloadedFileIdentity() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("history.wav"), seconds: 10)
        let cachedStream = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("cached-stream.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }
        let downloaded = song("netease:42:7")
        let downloadFile = song("Downloaded/history.wav")
        let onlineOnly = song("netease:42:8")
        let local = song("another.wav")
        player.configurePlayback(resolveResource: { PlaybackResource(url: $0 == onlineOnly.id ? cachedStream : file) },
                                 persistenceURL: directory.appendingPathComponent("queue.json"))
        player.configureOfflineSongs(historySong: { _, playedURL in playedURL == file ? downloadFile : nil }) {
            $0 == downloaded.id ? downloaded : nil
        }
        player.restoreOnlineIdentity(ownerID: "42")
        player.play([onlineOnly], from: "Online playlist", shuffled: false)
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == onlineOnly.id }

        player.invalidateOnlinePlayback(ownerID: nil)
        player.requestPlay([downloaded, local], from: "Downloaded playlist", shuffled: false)
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == downloadFile.id }
        player.skipForward()
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == local.id }

        XCTAssertEqual(player.playbackHistory.map(\.song.id), [downloadFile.id])
        XCTAssertEqual(player.recentlyPlayedSongs.map(\.id), [local.id, downloadFile.id])
        player.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(player.playbackHistory.map(\.song.id), [onlineOnly.id, downloadFile.id])
        await player.flushQueuePersistence()
    }

    private func waitForTrackHistory(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Track playback did not reach the expected audio state")
    }
    func testCrossfadePreferencePersistsAndOldRecordsDefaultOff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertFalse(model.isCrossfadeEnabled)
        model.toggleCrossfade()
        await model.flushQueuePersistence()
        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.crossfadeEnabled, true)
        let old = NowPlayingModel.SavedQueue(ids: ["a"], index: 0, elapsed: 0, repeatMode: .all, shuffled: false)
        try JSONEncoder().encode(old).write(to: url)
        model.restoreQueue(songs: [song("a")])
        XCTAssertFalse(model.isCrossfadeEnabled)
        XCTAssertFalse(model.isPlaying)
    }

    func testCircularUpcomingReorderPreservesCurrentOccurrence() {
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("a"), song("d")], currentIndex: 2, isPlaying: false)
        let current = model.entryIDs[2]
        model.reorderUpcoming(indices: [3, 0, 1], fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(model.currentIndex, 2)
        XCTAssertEqual(model.entryIDs[2], current)
        XCTAssertEqual(model.queue.map(\.id), ["b", "d", "a", "a"])
        model.removeQueueEntry(at: 0)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.entryIDs[1], current)
    }

    func testEmptyQueueAndInsertion() {
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        XCTAssertFalse(model.hasCurrent)
        XCTAssertTrue(model.upcoming.isEmpty)
        model.insertNext([song("a")])
        XCTAssertEqual(model.current.id, "a")
        model.reorderUpcoming(indices: [10], fromOffsets: IndexSet(integer: 0), toOffset: 0)
        XCTAssertEqual(model.queue.count, 1)
    }
    func testForwardCapabilityMatchesFiniteAndContinuingQueueActions() {
        let empty = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        XCTAssertFalse(empty.canSkipForward)

        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.repeatMode = .off
        XCTAssertTrue(model.canSkipForward)
        model.skipForward()
        XCTAssertEqual(model.current.id, "b")
        XCTAssertFalse(model.canSkipForward)
        model.skipForward()
        XCTAssertEqual(model.current.id, "b")
        model.repeatMode = .one
        XCTAssertFalse(model.canSkipForward)
        model.repeatMode = .all
        XCTAssertTrue(model.canSkipForward)
        model.skipForward()
        XCTAssertEqual(model.current.id, "a")

        let continuation = PlaybackQueueContinuation(ownerID: "42")
        model.play([song("radio")], from: "Radio", shuffled: false, continuation: continuation)
        model.repeatMode = .off
        var advanceRequests = 0
        model.replenishQueue = { identity, advance, ended in
            XCTAssertEqual(identity, continuation)
            XCTAssertFalse(ended)
            if advance { advanceRequests += 1 }
        }
        XCTAssertTrue(model.canSkipForward)
        model.skipForward()
        XCTAssertEqual(advanceRequests, 1)
        XCTAssertEqual(model.current.id, "radio")
        model.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertFalse(model.canSkipForward)
    }

    func testSystemNextCommandFollowsQueueRepeatContinuationAndShutdown() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: root) }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: root.appendingPathComponent("queue.json"))
        let command = MPRemoteCommandCenter.shared().nextTrackCommand
        XCTAssertTrue(command.isEnabled)
        model.repeatMode = .off
        model.select(1)
        XCTAssertFalse(command.isEnabled)
        model.appendLater([song("c")])
        XCTAssertTrue(command.isEnabled)
        model.removeQueueEntry(at: 2)
        XCTAssertFalse(command.isEnabled)
        model.repeatMode = .all
        XCTAssertTrue(command.isEnabled)
        model.repeatMode = .one
        XCTAssertFalse(command.isEnabled)

        model.play([song("radio")], from: "Radio", shuffled: false,
                   continuation: PlaybackQueueContinuation(ownerID: "42"))
        XCTAssertTrue(command.isEnabled)
        model.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertFalse(command.isEnabled)
        await model.flushQueuePersistence()
        model.shutdownPlayback()
        XCTAssertFalse(command.isEnabled)
    }

    func testRepeatAndManualQueueConfirmation() {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 1)
        model.skipForward()
        XCTAssertEqual(model.currentIndex, 0)
        model.appendLater([song("c")])
        model.requestPlay([song("d")], from: "new", shuffled: false)
        XCTAssertNotNil(model.pendingPlay)
        XCTAssertEqual(model.current.id, "a")
        model.confirmPendingPlay()
        XCTAssertEqual(model.current.id, "d")
    }
    func testSavedQueueRoundTrip() throws {
        let state = NowPlayingModel.SavedQueue(ids: ["a", "missing", "a"], index: 1, elapsed: 42, repeatMode: .one, shuffled: true, source: "album")
        let result = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(result.ids, state.ids)
        XCTAssertEqual(result.index, 1)
        XCTAssertEqual(result.elapsed, 42)
        XCTAssertEqual(result.repeatMode, .one)
    }
    func testRefreshReplacesMetadataWithoutChangingQueueOccurrencesOrPosition() {
        let model = NowPlayingModel(queue: [song("a"), song("a")], currentIndex: 1, isPlaying: false, elapsed: 12)
        let occurrences = model.entryIDs
        let fresh = LibrarySongItem(id: "a", title: "Updated title", artist: "Artist", album: "Folder", albumArtist: "Artist", trackNumber: 2, artwork: .missing)
        model.reconcileAvailability(songs: [fresh])
        XCTAssertEqual(model.current.title, "Updated title")
        XCTAssertEqual(model.entryIDs, occurrences)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 12)
    }

    func testRemovedCurrentStopsPlayback() {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0)
        model.reconcileAvailability(songs: [song("b")])
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.unavailableIDs, ["a"])
        XCTAssertEqual(model.queue.count, 2)
    }
    func testDuplicateOccurrencesAndShuffleRoundTrip() {
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("a"), song("c")], currentIndex: 0)
        let order = model.entryIDs
        XCTAssertEqual(Set(order).count, 4)
        model.isShuffled = true
        XCTAssertEqual(model.entryIDs.first, order.first)
        model.isShuffled = false
        XCTAssertEqual(model.entryIDs, order)
        model.appendLater([song("a")])
        XCTAssertEqual(Set(model.entryIDs).count, 5)
        model.reorderUpcoming(indices: [1, 2, 3, 4], fromOffsets: IndexSet(integer: 3), toOffset: 0)
        XCTAssertEqual(model.queue.map(\.id), ["a", "a", "b", "a", "c"])
    }

    func testRealAudioPlaybackSeekAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 10)!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 440 * 2 * .pi / 44100)) * 0.01 }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let state = root.appendingPathComponent("queue.json")
        let track = song("tone.wav")
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: state)
        model.play([track], from: "test", shuffled: false)
        for _ in 0..<50 where model.elapsed < 0.5 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertNil(model.errorMessage)
        XCTAssertGreaterThan(model.elapsed, 0.5, "Real AVPlayer must advance")
        model.elapsed = 4
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertGreaterThanOrEqual(model.elapsed, 4)
        model.togglePlayback()
        let savedElapsed = model.elapsed
        await model.flushQueuePersistence()
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { restored.shutdownPlayback() }
        restored.configurePlayback(resolveURL: { _ in url }, persistenceURL: state)
        restored.restoreQueue(songs: [track])
        XCTAssertEqual(restored.current.id, track.id)
        XCTAssertEqual(restored.elapsed, savedElapsed, accuracy: 0.1)
        XCTAssertFalse(restored.isPlaying)
        restored.reconcileAvailability(songs: [])
        XCTAssertEqual(restored.unavailableIDs, [track.id])
    }

    func testPreviousRestartsLoadedTrackFromBeginning() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appending(path: "track.wav"), seconds: 10)
        let model = NowPlayingModel(queue: [song("previous"), song("current")], currentIndex: 1, isPlaying: false)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: root) }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: root.appending(path: "queue.json"))
        model.startCurrent(at: 5)
        for _ in 0..<100 where model.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.liveElapsed, 5, accuracy: 0.002)

        model.skipBackward()
        for _ in 0..<100 where model.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.current.id, "current")
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.isLoading)
        XCTAssertEqual(model.liveElapsed, 0, accuracy: 0.002)
        let position = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double
        XCTAssertEqual(position, 0)
        await model.flushQueuePersistence()
    }

    func testAppendingToQueuePreservesInProgressCrossfade() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let first = try PlayerTestFixtures.silentAudio(at: root.appending(path: "first.wav"), seconds: 4)
        let second = try PlayerTestFixtures.silentAudio(at: root.appending(path: "second.wav"), seconds: 6)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: root) }
        model.configurePlayback(resolveResource: { id in PlaybackResource(url: id == "first" ? first : second) },
                                persistenceURL: root.appending(path: "queue.json"))
        model.toggleCrossfade()
        model.play([song("first"), song("second")], from: "test", shuffled: false)
        for _ in 0..<200 where !engine.isCrossfading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(engine.isCrossfading)

        model.appendLater([song("third")])
        XCTAssertTrue(engine.isCrossfading)
        for _ in 0..<200 where model.current.id == "first" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.current.id, "second")
        XCTAssertEqual(model.upcoming.map(\.id), ["third"])
        XCTAssertGreaterThan(model.liveElapsed, 1)
        await model.flushQueuePersistence()
    }

    func testCorruptAudioAndCorruptRestorationReportFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("broken.wav")
        try Data("broken".utf8).write(to: url)
        let state = root.appendingPathComponent("queue.json")
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: state)
        model.play([song("broken")], from: "test", shuffled: false)
        for _ in 0..<50 where model.errorMessage == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotNil(model.errorMessage)
        await model.flushQueuePersistence()
        try Data("broken".utf8).write(to: state)
        XCTAssertFalse(model.restoreQueue(songs: []))
        XCTAssertFalse(model.errorMessage?.contains("恢复失败") == true)
    }

    func testPlaybackAcceptanceCallbackWaitsForConfirmationAndSurvivesCancellation() {
        let model = NowPlayingModel(queue: [song("original")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.appendLater([song("manual")])
        var starts = 0
        model.requestPlay([song("batch")], from: "Roaming", shuffled: false, onStarted: { starts += 1 })
        XCTAssertEqual(starts, 0)
        model.pendingPlay = nil
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(model.current.id, "original")
        model.requestPlay([song("batch")], from: "Roaming", shuffled: false, onStarted: { starts += 1 })
        model.confirmPendingPlay()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(model.current.id, "batch")
        model.confirmPendingPlay()
        XCTAssertEqual(starts, 1)
        model.requestPlay([song("next")], startingAt: 0, from: "Next", onStarted: { starts += 1 })
        XCTAssertEqual(starts, 2)
        model.requestPlay([], from: "Empty", shuffled: false, onStarted: { starts += 1 })
        XCTAssertEqual(starts, 2)
    }

    func testContinuingSourceAppendsWithoutRepeatingOrManualQueue() {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 1, isPlaying: true)
        defer { model.shutdownPlayback() }
        model.repeatMode = .all
        let continuation = PlaybackQueueContinuation(ownerID: "42")
        model.play([song("a"), song("b")], startingAt: 1, from: "Radio", continuation: continuation)
        var askedToAdvance = false
        model.replenishQueue = { identity, advance, ended in
            XCTAssertEqual(identity, continuation)
            askedToAdvance = advance
            XCTAssertFalse(ended)
        }
        model.skipForward()
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertTrue(askedToAdvance)
        model.appendContinuing([song("c")])
        XCTAssertFalse(model.hasUserQueuedUpcoming)
        XCTAssertEqual(model.queue.map(\.id), ["a", "b", "c"])
        model.skipForward()
        XCTAssertEqual(model.current.id, "c")
    }

    func testContinuationWaitsForConfirmationAndFiniteReplacementClearsIt() {
        let model = NowPlayingModel(queue: [song("original")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        let continuation = PlaybackQueueContinuation(ownerID: "42")
        model.appendLater([song("manual")])
        model.requestPlay([song("radio")], from: "私人漫游", shuffled: false, continuation: continuation)
        XCTAssertEqual(model.pendingPlay?.continuation, continuation)
        XCTAssertNil(model.continuation)
        model.pendingPlay = nil
        XCTAssertNil(model.continuation)
        model.requestPlay([song("radio")], startingAt: 0, from: "私人漫游", continuation: continuation)
        model.confirmPendingPlay()
        XCTAssertEqual(model.continuation, continuation)
        model.sourceTitle = "Renamed source"
        XCTAssertTrue(model.queueContinues)
        model.play([song("local")], from: "私人漫游", shuffled: false)
        XCTAssertNil(model.continuation)
        XCTAssertFalse(model.queueContinues)
    }

    func testAccountInvalidationClearsActiveAndPendingContinuations() {
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        let continuation = PlaybackQueueContinuation(ownerID: "42")
        model.play([song("netease:42:1")], from: "Radio", shuffled: false, continuation: continuation)
        model.appendLater([song("manual")])
        model.requestPlay([song("netease:42:2")], from: "Radio", shuffled: false, continuation: continuation)
        XCTAssertNotNil(model.pendingPlay)
        model.invalidateOnlinePlayback(ownerID: "43")
        XCTAssertNil(model.continuation)
        XCTAssertNil(model.pendingPlay)
    }

    func testQueueEndStillRepeatsWhenTheSourceDoesNotContinue() {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 1, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.repeatMode = .all
        model.skipForward()
        XCTAssertEqual(model.current.id, "a")
    }

    func testSelectedSongWaitsForConfirmationAndKeepsIndex() {
        let model = NowPlayingModel(queue: [song("original")], currentIndex: 0)
        model.appendLater([song("manual")])
        model.requestPlay([song("first"), song("selected")], startingAt: 1, from: "album")
        XCTAssertEqual(model.current.id, "original")
        XCTAssertEqual(model.pendingPlay?.startingIndex, 1)
        model.confirmPendingPlay()
        XCTAssertEqual(model.current.id, "selected")
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.sourceTitle, "album")
        XCTAssertFalse(model.hasUserQueuedUpcoming)
        model.requestPlay([song("direct")], startingAt: 0, from: "direct")
        XCTAssertEqual(model.current.id, "direct")
        XCTAssertNil(model.pendingPlay)
    }

    private func queuePlayerState(in model: NowPlayingModel, prepared: Bool = false) async throws -> PlaybackDeckState {
        let engine = try XCTUnwrap(Mirror(reflecting: model).children.first { $0.label == "_audio" }?.value as? LocalPlaybackEngine)
        return await engine.debugBackendState(prepared: prepared)
    }

    func testClockKeepsUIProgressWithoutRepublishingNowPlayingUntilPlaybackChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        var first = song("first")
        first.duration = 99
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        model.configurePlayback(resolveURL: { $0 == "missing" ? nil : url }, persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }
        model.play([first, song("second"), song("missing")], from: "test", shuffled: false)
        for _ in 0..<100 where model.elapsed < 0.4 || model.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.errorMessage)
        XCTAssertGreaterThanOrEqual(model.elapsed, 0.4)
        let center = MPNowPlayingInfoCenter.default()
        let initial = try XCTUnwrap(center.nowPlayingInfo)
        XCTAssertEqual(initial[MPMediaItemPropertyPlaybackDuration] as? Double ?? 0, 4, accuracy: 0.1)
        XCTAssertEqual(initial[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        let publishedTime = try XCTUnwrap(initial[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double)
        let progress = model.elapsed
        for _ in 0..<100 where model.elapsed < progress + 0.4 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertGreaterThanOrEqual(model.elapsed, progress + 0.4)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, publishedTime,
                       "The system extrapolates elapsed time between semantic playback changes")

        model.togglePlayback()
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, model.elapsed)
        model.elapsed = 2
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 2)
        model.togglePlayback()
        let resume = try XCTUnwrap(engine.activation)
        await resume.value
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        model.select(1)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "second")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 0)
        model.select(2)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "missing")
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        await model.flushQueuePersistence()
    }

    func testManualNextReusesPreparedOccurrencesAndPreservesPauseAndLoop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("a")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        let state = root.appendingPathComponent("queue.json")
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: state)
        model.startCurrent()
        let ids = model.entryIDs
        for index in [1, 2, 0] {
            let prepared = try await queuePlayerState(in: model, prepared: true)
            model.select(index)
            let current = try await queuePlayerState(in: model)
            XCTAssertEqual(current.deckID, prepared.deckID, "Manual next should keep the prepared decoded stream")
            XCTAssertEqual(model.currentIndex, index)
            XCTAssertEqual(model.entryIDs, ids)
            XCTAssertFalse(model.isPlaying)
            XCTAssertEqual(model.elapsed, 0, accuracy: 0.01)
            await model.flushQueuePersistence()
            let saved = try XCTUnwrap(PlaybackQueuePersistence.load(from: state))
            XCTAssertEqual(saved.index, index)
        }
    }

    func testManualNextReusesPreparedItemWhilePlaying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: true)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        let prepared = try await queuePlayerState(in: model, prepared: true)
        model.select(1)
        let current = try await queuePlayerState(in: model)
        XCTAssertEqual(current.deckID, prepared.deckID)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.current.id, "b")
        await model.flushQueuePersistence()
    }

    func testPreparedAdvanceCommitsItsOwnQualityAndClearsUnknownLocalQuality() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let songs = [song("lossless-copy"), song("high-copy"), song("local-file")]
        let qualities: [String?] = ["lossless", "exhigh", nil]
        let model = NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveResource: { id in
            let index = try XCTUnwrap(songs.firstIndex { $0.id == id })
            return PlaybackResource(url: url, quality: qualities[index])
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(model.actualQuality, "lossless")
        for index in 1...2 {
            for _ in 0..<100 where (try await queuePlayerState(in: model, prepared: true)).itemID == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            let prepared = try await queuePlayerState(in: model, prepared: true)
            model.select(index)
            let current = try await queuePlayerState(in: model)
            XCTAssertEqual(current.deckID, prepared.deckID)
            XCTAssertEqual(model.currentIndex, index)
            XCTAssertEqual(model.actualQuality, qualities[index])
            XCTAssertFalse(model.isPlaying)
        }
        await model.flushQueuePersistence()
    }

    func testManualSelectionFallsBackForDifferentOrMissingPreparedItem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { id in id == "a" ? url : root.appendingPathComponent("missing.wav") },
                                persistenceURL: root.appendingPathComponent("queue.json"))
        model.repeatMode = .one
        model.startCurrent()
        let repeated = try await queuePlayerState(in: model, prepared: true)
        model.select(1)
        let current = try await queuePlayerState(in: model)
        XCTAssertNotEqual(current.deckID, repeated.deckID)
        XCTAssertNil(current.itemID)
        XCTAssertEqual(model.current.id, "b")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNotNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testManualPreviousLoadsRequestedItemRatherThanPreparedNext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("c")], currentIndex: 1, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in url }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        let preparedNext = try await queuePlayerState(in: model, prepared: true)
        model.select(0)
        let current = try await queuePlayerState(in: model)
        XCTAssertNotNil(current.itemID)
        XCTAssertNotEqual(current.deckID, preparedNext.deckID)
        XCTAssertEqual(model.current.id, "a")
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testSystemArtworkFollowsCurrentSongAndClearsMissingCover() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        var covered = song("covered")
        covered.artworkData = try XCTUnwrap(image.pngData())
        var corrupt = song("corrupt-cover")
        corrupt.artworkData = Data("not an image".utf8)
        let model = NowPlayingModel(queue: [covered, song("no-cover"), corrupt], currentIndex: 0, isPlaying: false)
        let stateURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: stateURL)
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: stateURL) }
        model.elapsed = 1
        for _ in 0..<50 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let first = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertEqual(first.bounds.size, CGSize(width: 12, height: 12))
        let shared = ArtworkRequestBox(first)
        let backgroundSize = await Task.detached { shared.artwork.image(at: CGSize(width: 12, height: 12))?.size }.value
        XCTAssertEqual(backgroundSize, CGSize(width: 12, height: 12))
        XCTAssertNotNil(first.image(at: CGSize(width: 12, height: 12)))
        model.elapsed = 2
        XCTAssertTrue(first === (MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork))
        model.select(1)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        model.select(2)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        model.select(0)
        for _ in 0..<50 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        await model.flushQueuePersistence()
    }

    func testTransientResourceFailureAutoRetriesAndSucceedsSilently() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false,
                                    playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
        model.repeatMode = .off
        defer { model.shutdownPlayback() }
        var attempts = 0
        model.configurePlayback(resolveResource: { _ in
            attempts += 1
            if attempts < 3 { throw URLError(.networkConnectionLost) }
            return PlaybackResource(url: url)
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testRepeatedTransientFailuresShowUnifiedMessageAndManualRetryRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("tone.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: true,
                                    playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
        model.repeatMode = .off
        defer { model.shutdownPlayback() }
        @MainActor final class FailureState {
            var attempts = 0
            var shouldFail = true
        }
        let state = FailureState()
        model.configurePlayback(resolveResource: { _ in
            state.attempts += 1
            if state.shouldFail { throw URLError(.timedOut) }
            return PlaybackResource(url: url)
        }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.startCurrent()
        await model.waitForResourceResolution()
        XCTAssertEqual(state.attempts, 3)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.errorMessage, NowPlayingModel.unifiedPlaybackErrorMessage)

        state.shouldFail = false
        model.retryCurrentPlayback()
        await model.waitForResourceResolution()
        XCTAssertEqual(state.attempts, 4)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPlaying)
        await model.flushQueuePersistence()
    }

    func testActionableErrorsSkipAutoRetryAndShowSpecificReason() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(Error, String)] = [
            (NeteaseAccountError.authenticationRequired, "请登录网易云音乐。"),
            (NeteaseMusicError.unavailable, "此歌曲当前没有可用的完整音源。"),
            (CocoaError(.fileReadNoSuchFile), "文件已移除或不可用"),
        ]
        for (error, expected) in cases {
            let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: true,
                                        playbackRetryDelays: [.milliseconds(10), .milliseconds(10)])
            defer { model.shutdownPlayback() }
            var attempts = 0
            model.configurePlayback(resolveResource: { _ in
                attempts += 1
                throw error
            }, persistenceURL: root.appendingPathComponent("queue-\(UUID().uuidString).json"))
            model.startCurrent()
            await model.waitForResourceResolution()
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(model.errorMessage, expected)
            XCTAssertFalse(model.isPlaying)
        }
    }

    func testNowPlayingPublishesQueueProgressPlaybackStateAndFavoriteCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("first.wav"), seconds: 4)
        let secondURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("second.wav"), seconds: 4)
        defer { try? FileManager.default.removeItem(at: root) }
        var favorites: Set<String> = ["first"]
        let model = NowPlayingModel(queue: [song("first"), song("second")], currentIndex: 0, isPlaying: false)
        model.resolveFavoriteState = { song in favorites.contains(song.id) }
        model.toggleFavoriteAction = { song in
            if favorites.contains(song.id) { favorites.remove(song.id) } else { favorites.insert(song.id) }
        }
        model.configurePlayback(resolveURL: { $0 == "first" ? firstURL : secondURL },
                                persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }

        let center = MPNowPlayingInfoCenter.default()
        let likeCommand = MPRemoteCommandCenter.shared().likeCommand
        XCTAssertTrue(likeCommand.isEnabled)
        XCTAssertTrue(likeCommand.isActive)

        model.togglePlayback()
        for _ in 0..<100 where !(model.isPlaying && center.playbackState == .playing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(center.playbackState, .playing)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 2)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 1.0)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyMediaType] as? UInt, MPNowPlayingInfoMediaType.audio.rawValue)

        model.togglePlayback()
        XCTAssertEqual(center.playbackState, .paused)

        favorites.remove("first")
        model.refreshRemoteFavoriteState()
        XCTAssertFalse(likeCommand.isActive)

        model.select(1)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueIndex] as? Int, 1)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackQueueCount] as? Int, 2)
        XCTAssertFalse(likeCommand.isActive)

        favorites.insert("second")
        model.refreshRemoteFavoriteState()
        XCTAssertTrue(likeCommand.isActive)

        model.shutdownPlayback()
        XCTAssertEqual(center.playbackState, .stopped)
        XCTAssertFalse(likeCommand.isEnabled)
        XCTAssertFalse(likeCommand.isActive)
        await model.flushQueuePersistence()
    }

    func testMediaSessionDeduplicatesUnchangedPublishesAndSetsContentIdentifier() {
        let session = PlaybackMediaSession(play: {}, pause: {}, next: {}, previous: {}, seek: { _ in })
        defer { session.shutdown() }
        let meta = PlaybackMediaSession.Metadata(
            id: "track-1", title: "Song A", artist: "Artist A", album: "Album A",
            queueIndex: 0, queueCount: 2
        )

        session.update(meta, elapsed: 10, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 1)
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "track-1"
        )

        // Same track, rate, and elapsed within drift tolerance must not republish.
        session.update(meta, elapsed: 10.1, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 1)

        // Significant elapsed jump (seek) must republish.
        session.update(meta, elapsed: 45, duration: 180, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 2)

        // Rate change (pause) must republish, and repeated paused calls at same position must not.
        session.update(meta, elapsed: 45, duration: 180, playbackRate: 0)
        XCTAssertEqual(session.publishCount, 3)
        session.update(meta, elapsed: 45.01, duration: 180, playbackRate: 0)
        XCTAssertEqual(session.publishCount, 3)

        // Track change must republish and update content identifier.
        let nextMeta = PlaybackMediaSession.Metadata(
            id: "track-2", title: "Song B", artist: "Artist B", album: "Album B",
            queueIndex: 1, queueCount: 2
        )
        session.update(nextMeta, elapsed: 0, duration: 200, playbackRate: 1)
        XCTAssertEqual(session.publishCount, 4)
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "track-2"
        )
    }

    func testReconcileAvailabilitySkipsNowPlayingRepublishForUnrelatedQueueSong() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstURL = try PlayerTestFixtures.silentAudio(at: root.appendingPathComponent("first.wav"), seconds: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NowPlayingModel(queue: [song("first"), song("second")], currentIndex: 0, isPlaying: false)
        model.configurePlayback(resolveURL: { _ in firstURL }, persistenceURL: root.appendingPathComponent("queue.json"))
        defer { model.shutdownPlayback() }

        model.togglePlayback()
        for _ in 0..<100 where !(model.isPlaying && MPNowPlayingInfoCenter.default().playbackState == .playing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let publishesBefore = model.mediaSessionPublishCountForTesting

        let updatedOther = LibrarySongItem(id: "second", title: "Updated Second", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        model.reconcileAvailability(songs: [song("first"), updatedOther])
        XCTAssertEqual(model.mediaSessionPublishCountForTesting, publishesBefore,
                       "Updating a non-current queue item must not republish MPNowPlayingInfoCenter")

        let updatedCurrent = LibrarySongItem(id: "first", title: "Updated First", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        model.reconcileAvailability(songs: [updatedCurrent, updatedOther])
        XCTAssertEqual(model.mediaSessionPublishCountForTesting, publishesBefore + 1,
                       "Updating the active track metadata must republish MPNowPlayingInfoCenter")
        XCTAssertEqual(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Updated First")
        await model.flushQueuePersistence()
    }

    func testSkipBackwardWrapsInRepeatAllOnlyWhenEligible() {
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("c")], currentIndex: 0, isPlaying: false, elapsed: 1)
        defer { model.shutdownPlayback() }
        let source = NeoMusicPlaybackSource(model: model)

        model.repeatMode = .all
        XCTAssertEqual(source.previousInOrder?.index, 2)
        model.skipBackward()
        XCTAssertEqual(model.currentIndex, 2)

        model.select(0)
        model.repeatMode = .off
        XCTAssertNil(source.previousInOrder)
        model.skipBackward()
        XCTAssertEqual(model.currentIndex, 0)

        model.repeatMode = .one
        XCTAssertNil(source.previousInOrder)
        model.skipBackward()
        XCTAssertEqual(model.currentIndex, 0)

        model.play([song("single")], from: "Single", shuffled: false)
        model.repeatMode = .all
        XCTAssertNil(source.previousInOrder)
        model.skipBackward()
        XCTAssertEqual(model.currentIndex, 0)

        let continuation = PlaybackQueueContinuation(ownerID: "42")
        model.play([song("r1"), song("r2")], startingAt: 0, from: "Radio", continuation: continuation)
        model.repeatMode = .all
        XCTAssertNil(source.previousInOrder)
        model.skipBackward()
        XCTAssertEqual(model.currentIndex, 0)
    }

    func testRoamingStationsSkipRepeatAllAndNormalizeRepeatMode() async {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }

        let roamingKinds: [PlaybackQueueContinuation.Kind?] = [nil, .similarArtistRoaming, .similarSongRoaming]
        for kind in roamingKinds {
            model.play([song("finite")], from: "Album", shuffled: false)
            model.repeatMode = .all
            XCTAssertEqual(model.repeatMode, .all)

            let continuation = PlaybackQueueContinuation(ownerID: "42", kind: kind, sourceIDs: kind == nil ? nil : [101])
            var replenishCalls: [(PlaybackQueueContinuation, Bool, Bool)] = []
            model.replenishQueue = { identity, advance, ended in
                replenishCalls.append((identity, advance, ended))
            }

            model.play([song("netease:42:1"), song("netease:42:2")], from: "漫游", shuffled: false, continuation: continuation)
            XCTAssertTrue(model.isRoamingContinuation)
            XCTAssertEqual(model.repeatMode, .off, "Entering roaming must normalize Repeat All to Off")

            model.cycleRepeat()
            XCTAssertEqual(model.repeatMode, .one, "Roaming cycleRepeat must skip Repeat All and enter Repeat One")

            replenishCalls.removeAll()
            model.cycleRepeat()
            XCTAssertEqual(model.repeatMode, .off, "Roaming cycleRepeat must return directly from Repeat One to Off")
            XCTAssertEqual(replenishCalls.count, 1, "Exiting Repeat One in roaming should proactively trigger replenishment")
            XCTAssertEqual(replenishCalls.first?.0, continuation)
            XCTAssertEqual(replenishCalls.first?.1, false)
            XCTAssertEqual(replenishCalls.first?.2, false)

            model.repeatMode = .all
            XCTAssertEqual(model.repeatMode, .off, "Assigning Repeat All directly while roaming must normalize to Off")
        }

        // Heart Mode / automatic recommendations must keep Repeat All stopping continuation.
        model.play([song("seed"), song("original")], from: "Playlist", shuffled: false)
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [self.song("rec-1")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertFalse(model.isRoamingContinuation)
        XCTAssertEqual(model.continuation?.kind, .recommendations)
        model.cycleRepeat()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.repeatMode, .all)
    }
}

private final class ArtworkRequestBox: @unchecked Sendable {
    let artwork: MPMediaItemArtwork
    init(_ artwork: MPMediaItemArtwork) { self.artwork = artwork }
}
