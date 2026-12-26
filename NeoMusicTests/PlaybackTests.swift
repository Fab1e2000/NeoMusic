import XCTest
import FrontAMCore
import FrontAMPages
import FrontAMPlayer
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
    func testQueueCrossfadeToggleControlsAutoMixWhileLegacyCrossfadeStaysOff() async throws {
        let suite = "PlaybackTests.AutoMix.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false, defaults: defaults, makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        _ = model.ensureAudioEngine()
        let source = NeoMusicPlaybackSource(model: model)

        XCTAssertFalse(model.isAutoMixEnabled)
        XCTAssertFalse(source.isCrossfadeEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)

        source.toggleCrossfade()
        XCTAssertTrue(model.isAutoMixEnabled)
        XCTAssertTrue(source.isCrossfadeEnabled)
        XCTAssertTrue(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)

        // Legacy 3s crossfade stays disabled on save and restore even when AutoMix is toggled.
        model.saveQueue()
        await model.flushQueuePersistence()
        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.crossfadeEnabled, false)

        source.toggleCrossfade()
        XCTAssertFalse(model.isAutoMixEnabled)
        XCTAssertFalse(source.isCrossfadeEnabled)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)

        let legacyEnabled = NowPlayingModel.SavedQueue(
            ids: ["a"], index: 0, elapsed: 0, repeatMode: .all, shuffled: false, crossfadeEnabled: true
        )
        try JSONEncoder().encode(legacyEnabled).write(to: url)
        model.restoreQueue(songs: [song("a")])
        XCTAssertFalse(engine.crossfadeEnabled)
        XCTAssertFalse(model.isAutoMixEnabled)
        XCTAssertFalse(model.isPlaying)
    }

    func testSongTransitionStyleMutualExclusionPersistenceAndPlayerButtonBinding() {
        let suite = "NeoMusic.SongTransitionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false, defaults: defaults, makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        _ = model.ensureAudioEngine()
        let source = NeoMusicPlaybackSource(model: model)

        // Default: both transitions off, style defaults to AutoMix, crossfade duration defaults to 4s.
        XCTAssertFalse(model.isSongTransitionEnabled)
        XCTAssertEqual(model.songTransitionStyle, .autoMix)
        XCTAssertEqual(model.crossfadeDuration, 4)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)
        XCTAssertFalse(source.isCrossfadeEnabled)

        // Switch style to conservative crossfade and enable via Settings master toggle.
        model.songTransitionStyle = .crossfade
        model.crossfadeDuration = 7
        model.isSongTransitionEnabled = true
        XCTAssertTrue(source.isCrossfadeEnabled)
        XCTAssertFalse(model.isAutoMixEnabled)
        XCTAssertTrue(model.isConservativeCrossfadeEnabled)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertTrue(engine.crossfadeEnabled)
        XCTAssertEqual(engine.crossfadeDuration, 7)

        // Player button toggles off both, then back on -> restores selected crossfade style.
        source.toggleCrossfade()
        XCTAssertFalse(model.isSongTransitionEnabled)
        XCTAssertFalse(source.isCrossfadeEnabled)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)

        source.toggleCrossfade()
        XCTAssertTrue(model.isSongTransitionEnabled)
        XCTAssertEqual(model.songTransitionStyle, .crossfade)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertTrue(engine.crossfadeEnabled)

        // Switching style to AutoMix while enabled disables crossfade and enables AutoMix (strict mutual exclusion).
        model.songTransitionStyle = .autoMix
        XCTAssertTrue(model.isAutoMixEnabled)
        XCTAssertFalse(model.isConservativeCrossfadeEnabled)
        XCTAssertTrue(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)

        // Out-of-range duration clamps cleanly to 1...12.
        model.crossfadeDuration = 99
        XCTAssertEqual(model.crossfadeDuration, 12)
        model.crossfadeDuration = 0
        XCTAssertEqual(model.crossfadeDuration, 1)

        // Persistence across restart remembers crossfade style, enabled state, and duration.
        model.songTransitionStyle = .crossfade
        model.crossfadeDuration = 6
        model.isSongTransitionEnabled = true

        let restoredEngine = LocalPlaybackEngine()
        let restored = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false, defaults: defaults, makeAudioEngine: { restoredEngine })
        defer { restored.shutdownPlayback() }
        _ = restored.ensureAudioEngine()
        XCTAssertTrue(restored.isSongTransitionEnabled)
        XCTAssertEqual(restored.songTransitionStyle, .crossfade)
        XCTAssertEqual(restored.crossfadeDuration, 6)
        XCTAssertFalse(restoredEngine.autoMixEnabled)
        XCTAssertTrue(restoredEngine.crossfadeEnabled)
        XCTAssertEqual(restoredEngine.crossfadeDuration, 6)
    }

    func testLegacyAutoMixDefaultMigratesToSongTransitionEnabled() {
        let suite = "NeoMusic.LegacyAutoMixMigration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppDefaultsKey.autoMixEnabled)
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false, defaults: defaults)
        defer { model.shutdownPlayback() }
        XCTAssertTrue(model.isSongTransitionEnabled)
        XCTAssertEqual(model.songTransitionStyle, .autoMix)
        XCTAssertTrue(model.isAutoMixEnabled)
        XCTAssertEqual(model.crossfadeDuration, 4)
    }

    func testRetryCurrentPlaybackNearEndOfTrackRestartsFromZero() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try PlayerTestFixtures.silentAudio(seconds: 10)
        defer { try? FileManager.default.removeItem(at: file) }
        let track = LibrarySongItem(id: "end-retry", title: "End", artist: "A", album: "B", albumArtist: "A", trackNumber: 1, artwork: .missing, duration: 10)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [track], currentIndex: 0, isPlaying: false, elapsed: 9.8, makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in file }, persistenceURL: root.appendingPathComponent("queue.json"))
        model.retryCurrentPlayback()
        XCTAssertTrue(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.elapsed, 0, accuracy: 0.25)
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

    func testAppendingToQueueAdvancesCleanlyWithLegacyCrossfadeDisabled() async throws {
        let suite = "PlaybackTests.Append.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let first = try PlayerTestFixtures.silentAudio(at: root.appending(path: "first.wav"), seconds: 2)
        let second = try PlayerTestFixtures.silentAudio(at: root.appending(path: "second.wav"), seconds: 4)
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults, makeAudioEngine: { engine })
        defer { model.shutdownPlayback(); try? FileManager.default.removeItem(at: root) }
        model.configurePlayback(resolveResource: { id in PlaybackResource(url: id == "first" ? first : second) },
                                persistenceURL: root.appending(path: "queue.json"))
        model.toggleCrossfade()
        model.play([song("first"), song("second")], from: "test", shuffled: false)
        for _ in 0..<100 where !engine.isPlaybackConfirmed { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(engine.crossfadeEnabled)
        XCTAssertFalse(engine.isCrossfading)

        model.appendLater([song("third")])
        XCTAssertFalse(engine.isCrossfading)
        for _ in 0..<250 where model.current.id == "first" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.current.id, "second")
        XCTAssertEqual(model.upcoming.map(\.id), ["third"])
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
        defer { model.shutdownPlayback() }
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
        if let resume = engine.activation {
            await resume.value
        } else {
            for _ in 0..<100 where !engine.isPlaybackConfirmed {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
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

    func testImmersiveLockScreen3x4StaticArtworkPublishesAndClears() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { context in
            UIColor.systemPink.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let pngData = try XCTUnwrap(image.pngData())
        let session = PlaybackMediaSession(play: {}, pause: {}, next: {}, previous: {}, seek: { _ in })
        defer { session.shutdown() }

        // Let the test-host app finish its initial launch/restoration before asserting on the shared
        // MPNowPlayingInfoCenter singleton so startup queue restoration does not overwrite this test.
        try await Task.sleep(for: .milliseconds(350))

        let base = PlaybackMediaSession.Metadata(
            id: "immersive-track",
            title: "Track",
            artist: "Artist",
            album: "Album",
            artwork: pngData,
            immersiveLockScreenArtwork: true
        )
        session.update(base, elapsed: 1, duration: 120, playing: true)
        // Must attach 3:4 animated artwork synchronously on track change to prevent Lock Screen
        // from falling back to the traditional rounded-square placeholder card while loading.
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )
        for _ in 0..<100 where MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyExternalContentIdentifier] as? String,
            "immersive-track"
        )
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        var noCover = base
        noCover.id = "no-cover-track"
        noCover.artwork = nil
        session.update(noCover, elapsed: 0, duration: 120, playing: true)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork])

        session.update(base, elapsed: 1, duration: 120, playing: true)
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        var disabled = base
        disabled.immersiveLockScreenArtwork = false
        session.update(disabled, elapsed: 2, duration: 120, playing: true)
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork])

        // Verify adjacent artwork preloading makes the next track's artwork + 3:4 immediately synchronous.
        let nextImage = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let nextPNG = try XCTUnwrap(nextImage.pngData())
        session.preloadAdjacentArtwork([.init(artwork: nextPNG, artworkURL: nil)], immersiveLockScreenArtwork: true)
        await session.waitForArtworkPreloadForTesting()
        let nextTrack = PlaybackMediaSession.Metadata(
            id: "preloaded-next",
            title: "Next",
            artist: "Artist",
            album: "Album",
            artwork: nextPNG,
            immersiveLockScreenArtwork: true
        )
        session.update(nextTrack, elapsed: 0, duration: 120, playing: true)
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork])
        XCTAssertTrue(
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoProperty3x4AnimatedArtwork] is MPMediaItemAnimatedArtwork
        )

        // Verify 3:4 renderer produces exact 1200x1600 aspect-filled center-cropped artwork.
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: format).image { ctx in
            UIColor.red.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 25, height: 200))
            UIColor(red: 0.25, green: 0.65, blue: 0.55, alpha: 1).setFill()
            ctx.fill(CGRect(x: 25, y: 0, width: 150, height: 200))
            UIColor.blue.setFill()
            ctx.fill(CGRect(x: 175, y: 0, width: 25, height: 200))
        }
        let rendered = await PlaybackMediaSession.renderExtended3x4Artwork(from: sample)
        let extended = try XCTUnwrap(rendered)
        XCTAssertEqual(extended.size, CGSize(width: 1200, height: 1600))
        let cgExtended = try XCTUnwrap(extended.cgImage)
        XCTAssertEqual(cgExtended.width, 1200)
        XCTAssertEqual(cgExtended.height, 1600)
        var rgba = [UInt8](repeating: 0, count: 1200 * 1600 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: 1200, height: 1600, bitsPerComponent: 8, bytesPerRow: 1200 * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ))
        ctx.draw(cgExtended, in: CGRect(x: 0, y: 0, width: 1200, height: 1600))
        for y in [10, 800, 1590] {
            let off = (y * 1200 + 600) * 4
            XCTAssertGreaterThan(Int(rgba[off + 1]), 140, "Center-cropped 3:4 artwork should fill full height from top to bottom")
            XCTAssertLessThan(Int(rgba[off]), 100, "Center column should stay within the center teal region")
        }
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
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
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

    func testAutoplayDisabledInRoamingAndPreservesQueueSource() async {
        let model = NowPlayingModel(queue: [song("seed"), song("original")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        let source = NeoMusicPlaybackSource(model: model)
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [self.song("rec-1")] }

        for kind in [nil, PlaybackQueueContinuation.Kind.similarArtistRoaming, .similarSongRoaming] {
            let continuation = PlaybackQueueContinuation(ownerID: "42", kind: kind, sourceIDs: kind == nil ? nil : [101])
            model.play([song("netease:42:1")], from: "漫游", shuffled: false, continuation: continuation)
            XCTAssertFalse(model.canAutomaticallyContinue)
            XCTAssertFalse(source.canAutomaticallyContinue)
            model.toggleAutomaticContinuation()
            XCTAssertFalse(model.isAutomaticContinuationEnabled)
            XCTAssertNil(model.recommendationTask)
        }

        model.play([song("seed"), song("original")], from: "我的歌单", shuffled: false)
        XCTAssertTrue(model.canAutomaticallyContinue)
        XCTAssertTrue(source.canAutomaticallyContinue)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")

        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")
        XCTAssertEqual(source.automaticContinuationStartID, model.entryIDs.last)
        XCTAssertEqual(source.upcomingQueueEntries.map { $0.song.id }, ["original", "rec-1"])

        model.toggleAutomaticContinuation()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(source.automaticContinuationDescription, "来自我的歌单")
    }

    func testDelayedSimilarStationCannotReplaceNewPlaybackOrConfirmation() async {
        let model = NowPlayingModel(queue: [song("netease:42:1"), song("second")], currentIndex: 0)
        defer { model.shutdownPlayback() }
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .similarSongRoaming, sourceIDs: [1])
        let batch = [song("netease:42:1"), song("netease:42:2")]
        func delayedResponse() -> Task<Void, Never> {
            let token = model.playbackToken
            return Task { @MainActor in
                await Task.yield()
                model.requestSimilarStation(batch, seedID: 1, currentSongID: model.current.onlineSongID,
                                            from: "相似歌曲", continuation: station, requestedAt: token) {
                    XCTFail("Stale station activated")
                }
            }
        }
        let skipped = delayedResponse()
        model.select(1)
        await skipped.value
        XCTAssertEqual(model.current.id, "second")
        let replaced = delayedResponse()
        model.play([song("new")], from: "搜索", shuffled: false)
        await replaced.value
        XCTAssertEqual(model.current.id, "new")
        model.insertNext([song("manual")])
        let pending = delayedResponse()
        model.requestPlay([song("other")], from: "资料库", shuffled: false, givesFeedback: false)
        await pending.value
        XCTAssertEqual(model.pendingPlay?.source, "资料库")
        let cleared = delayedResponse()
        model.clearQueue()
        await cleared.value
        XCTAssertTrue(model.queue.isEmpty)
    }

    func testSimilarStationJumpsImmediatelyToSimilarSongsWhenSeedIsCurrentAndConfirmsManualReplacement() async throws {
        let seed = song("netease:42:1"), similar = song("netease:42:2"), third = song("netease:42:3")
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .similarSongRoaming, sourceIDs: [1])
        let audioURL = URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        _ = try PlayerTestFixtures.silentAudio(at: audioURL, seconds: 2)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        for current in [seed, song("Music/download.flac")] {
            let model = NowPlayingModel(queue: [song("past"), current, song("old")], currentIndex: 1, elapsed: 37)
            defer { model.shutdownPlayback() }
            let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            model.configurePlayback(resolveURL: { _ in audioURL }, persistenceURL: url)
            let entry = model.currentEntryID
            model.loadedEntry = entry
            model.isPlayingDownloadedResource = current != seed
            model.repeatMode = .all
            let generation = model.playbackGeneration
            let id = HomeMusicIntegration.currentOnlineSongID(current, owner: "42") { $0 == "Music/download.flac" ? 1 : nil }
            var starts = 0
            func apply(_ batch: [LibrarySongItem]) {
                model.requestSimilarStation(batch, seedID: 1, currentSongID: id, from: "相似歌曲",
                                            continuation: station, requestedAt: model.playbackToken) { starts += 1 }
            }
            apply([seed])
            XCTAssertEqual(model.current, current)
            XCTAssertEqual(model.upcoming, [song("old")])
            XCTAssertEqual(starts, 0)
            if current == seed {
                model.pendingRecommendation = PlaybackQueueContinuation(ownerID: "42", kind: .recommendations)
                model.appendLater([song("manual")])
            }
            apply([seed, similar, third, seed])
            if current == seed {
                XCTAssertEqual(starts, 0)
                XCTAssertTrue(model.hasUserQueuedUpcoming)
                model.confirmPendingPlay()
            }
            XCTAssertEqual(starts, 1)
            XCTAssertEqual(model.queue, [current, similar, third])
            XCTAssertEqual(model.current, similar)
            XCTAssertEqual(model.previous, current)
            XCTAssertEqual(model.upcoming, [third])
            XCTAssertNotEqual(model.currentEntryID, entry)
            XCTAssertGreaterThan(model.playbackGeneration, generation)
            XCTAssertTrue(model.isPlaying)
            XCTAssertTrue(model.isRoamingContinuation)
            XCTAssertFalse(model.isAutomaticContinuationEnabled)
            XCTAssertEqual(model.continuation, station)
            XCTAssertEqual(model.sourceTitle, "相似歌曲")
            XCTAssertEqual(model.repeatMode, .off)
            await model.flushQueuePersistence()
            let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
            XCTAssertEqual(saved.ids, [current.id, similar.id, third.id])
            XCTAssertEqual(saved.index, 1)
            XCTAssertEqual(saved.continuation, station)
            XCTAssertEqual(saved.source, "相似歌曲")
            model.skipBackward()
            XCTAssertEqual(model.current, current)
        }
        let other = NowPlayingModel(queue: [song("other")], currentIndex: 0)
        defer { other.shutdownPlayback() }
        other.requestSimilarStation([seed, similar], seedID: 1, currentSongID: nil, from: "相似歌曲",
                                    continuation: station, requestedAt: other.playbackToken) {}
        XCTAssertEqual(other.current, seed)
        XCTAssertEqual(other.upcoming, [similar])
    }

    func testDownloadedHeartModeCanOnlyBeTurnedOffOffline() async {
        let model = NowPlayingModel(queue: [song("Music/download.flac"), song("original")], currentIndex: 0, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        model.sourceTitle = "我的歌单"
        model.isPlayingDownloadedResource = true
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [self.song("netease:42:2")] }
        model.recommendationsOffline = { true }
        XCTAssertFalse(model.canAutomaticallyContinue)
        model.toggleAutomaticContinuation()
        XCTAssertNil(model.recommendationTask)
        model.recommendationsOffline = { false }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.recommendationsOffline = { true }
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        XCTAssertTrue(model.canAutomaticallyContinue)
        model.toggleAutomaticContinuation()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.upcoming, [song("original")])
        XCTAssertEqual(NeoMusicPlaybackSource(model: model).automaticContinuationDescription, "来自我的歌单")
    }

    func testDownloadedNeteaseHeartModeQualityBadgeAndSimilarMenuWiring() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let storeDir = root.appending(path: "store", directoryHint: .isDirectory)
        let audioDir = root.appending(path: "Music", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let downloadedRelPath = "Music/downloaded.wav"
        let localRelPath = "Music/user-local.wav"
        _ = try PlayerTestFixtures.silentAudio(at: root.appending(path: downloadedRelPath), seconds: 2)
        _ = try PlayerTestFixtures.silentAudio(at: root.appending(path: localRelPath), seconds: 2)

        let downloadedSong = song(downloadedRelPath)
        let pureLocalSong = song(localRelPath)
        let onlineSong = LibrarySongItem(
            id: "netease:42:9001",
            title: "云端歌曲",
            artist: "歌手",
            album: "专辑",
            albumArtist: "歌手",
            trackNumber: 1,
            artwork: .missing
        )

        // Heart Mode seed resolution for downloaded NetEase track vs pure local file.
        XCTAssertEqual(
            HomeMusicIntegration.currentOnlineSongID(
                downloadedSong,
                owner: "42",
                downloadedOnlineSongID: { $0 == downloadedRelPath ? 9001 : nil }
            ),
            9001
        )
        XCTAssertNil(
            HomeMusicIntegration.currentOnlineSongID(
                pureLocalSong,
                owner: "42",
                downloadedOnlineSongID: { $0 == downloadedRelPath ? 9001 : nil }
            )
        )

        let suite = "PlaybackTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let container = AppContainer(albumDefaults: defaults, documents: root, store: storeDir)
        defer { container.player.shutdownPlayback() }
        container.songLibrary.replace([downloadedSong, pureLocalSong])
        container.songLibrary.replaceExternalSongs([onlineSong], source: "test")
        container.catalog.downloadedOnlineSongID = { $0 == downloadedRelPath ? 9001 : nil }
        container.songLibrary.downloadedFileID = { id in
            if id == onlineSong.id || id == downloadedRelPath { return downloadedRelPath }
            return nil
        }

        var playedSimilarIDs: [String] = []
        var bridge = OnlineBridge()
        bridge.playSimilarSongs = { playedSimilarIDs.append($0.id) }
        bridge.supportsSimilarSongs = { song in
            song.onlineSongID != nil || container.catalog.downloadedOnlineSongID?(song.id) != nil
        }
        container.installOnlineBridge(bridge)

        // Unified downloaded localFile badge regardless of online vs local entry point.
        container.player.configurePlayback(
            resolveResource: { id in
                if id == onlineSong.id || id == downloadedRelPath {
                    return PlaybackResource(
                        url: root.appending(path: downloadedRelPath),
                        quality: NeteaseMusicQuality.lossless.rawValue,
                        isDownloaded: true
                    )
                }
                return PlaybackResource(url: root.appending(path: localRelPath))
            },
            persistenceURL: storeDir.appending(path: "queue.json")
        )
        container.player.restoreOnlineIdentity(ownerID: "42")
        container.playbackAccountID = "42"
        let actions = container.playerActions(navigate: { _, _ in }, openAudioQualitySettings: {})

        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        for _ in 0..<100 where !container.player.isPlayingDownloadedResource {
            try await Task.sleep(for: .milliseconds(20))
        }
        let onlineTrack = PlayerTrack(id: onlineSong.id, title: onlineSong.title, artists: onlineSong.artist, albumTitle: onlineSong.album, coverURL: nil, duration: 2)
        let badge = try XCTUnwrap(actions.audioQuality(for: onlineTrack))
        XCTAssertEqual(badge.kind, .localFile)
        XCTAssertEqual(badge.title, "WAV")
        XCTAssertEqual(badge.detail, "已下载 · 无损")
        XCTAssertTrue(badge.allowsSettings)

        container.player.play([pureLocalSong], from: "本地歌曲", shuffled: false)
        await container.player.waitForResourceResolution()
        let pureLocalTrack = PlayerTrack(id: pureLocalSong.id, title: pureLocalSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        let localBadge = try XCTUnwrap(actions.audioQuality(for: pureLocalTrack))
        XCTAssertEqual(localBadge.kind, .localFile)
        XCTAssertFalse(localBadge.allowsSettings)

        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        for _ in 0..<100 where !container.player.isPlayingDownloadedResource {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(container.player.displaysDownloadedQuality())
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), "已下载（无损）")

        // The download record still exists while a cached online file is loaded.
        let cachedURL = root.appending(path: "cached.wav")
        _ = try PlayerTestFixtures.silentAudio(at: cachedURL, seconds: 10)
        container.player.configurePlayback(resolveResource: { _ in
            PlaybackResource(url: cachedURL, quality: NeteaseMusicQuality.high.rawValue)
        }, persistenceURL: storeDir.appending(path: "queue.json"))
        container.player.play([onlineSong], from: "云端歌单", shuffled: false)
        await container.player.waitForResourceResolution()
        container.player.offlineSongIDs.insert(onlineSong.id)
        XCTAssertEqual(container.player.loadedAudioFileURL, cachedURL)
        XCTAssertFalse(container.player.displaysDownloadedQuality())
        XCTAssertEqual(actions.audioQuality(for: onlineTrack)?.kind, .high)
        XCTAssertEqual(MusicQualitySettingsPage.actualQuality(for: container.player), NeteaseMusicQuality.high.title)

        // Player & song menu "播放相似歌曲": enabled for online + downloaded NetEase, hidden for pure local.
        let downloadedTrack = PlayerTrack(id: downloadedSong.id, title: downloadedSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        let localTrack = PlayerTrack(id: pureLocalSong.id, title: pureLocalSong.title, artists: "", albumTitle: "", coverURL: nil, duration: 2)
        XCTAssertTrue(actions.canPlaySimilar(onlineTrack))
        XCTAssertTrue(actions.canPlaySimilar(downloadedTrack))
        XCTAssertFalse(actions.canPlaySimilar(localTrack))
        actions.playSimilar?(downloadedTrack)
        XCTAssertEqual(playedSimilarIDs, [downloadedSong.id])

        let songMenu = container.songActions(for: .category(.songs))
        let onlineTitles = songMenu.sections(for: onlineSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        let downloadedTitles = songMenu.sections(for: downloadedSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        let localTitles = songMenu.sections(for: pureLocalSong, goToAlbum: {}).flatMap { $0.map(\.title) }
        XCTAssertTrue(onlineTitles.contains("播放相似歌曲"))
        XCTAssertTrue(downloadedTitles.contains("播放相似歌曲"))
        XCTAssertFalse(localTitles.contains("播放相似歌曲"))
    }

    func testPauseMicroFadeCompletesAcrossConcurrentPrepareNextAndEntersStandby() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 8)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: songA, autoplay: true)
        for _ in 0..<150 {
            if engine.isPlaybackConfirmed {
                let masterVolume = await Task { @PlaybackAudioActor in
                    backend.graph.masterVolume
                }.value
                if masterVolume >= 0.99 { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Trigger pause and immediately bump backend latestSequence mid-micro-fade via prepareNext & crossfadeDuration.
        engine.pause()
        try await Task.sleep(for: .milliseconds(6))
        engine.prepareNext(url: songB)
        engine.crossfadeDuration = 5

        // After the 34ms micro-fade finishes, the underlying player node MUST be paused in warm standby (volume == 0).
        var enteredWarmStandby = false
        for _ in 0..<40 {
            let state = await Task { @PlaybackAudioActor in
                (backend.player.rate, backend.graph.masterVolume, backend.graph.engine.isRunning)
            }.value
            if state.0 == 0 && state.1 == 0 && state.2 {
                enteredWarmStandby = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(enteredWarmStandby, "Concurrent prepareNext during pause micro-fade must not abort player.pause()")

        // Standby timer (3.0s) must stop AVAudioEngine and restore masterVolume to 1.
        var exitedStandby = false
        for _ in 0..<180 {
            let state = await Task { @PlaybackAudioActor in
                (backend.graph.engine.isRunning, backend.graph.masterVolume)
            }.value
            if !state.0 && state.1 == 1 {
                exitedStandby = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(exitedStandby, "Warm standby must pause AVAudioEngine after timeout and restore masterVolume")

        // Resuming playback must fade back to full volume cleanly.
        engine.play()
        var resumedFullVolume = false
        for _ in 0..<100 {
            let ok = await Task { @PlaybackAudioActor in
                backend.player.rate > 0 && backend.graph.masterVolume >= 0.99
            }.value
            if ok { resumedFullVolume = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(resumedFullVolume)
    }

    func testSeekDuringPauseMicroFadeStillSchedulesStandbyEngineShutdown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 8)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 8)

        let backend = PlaybackAudioBackend()
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }

        engine.load(url: songA, nextURL: songB, autoplay: true)
        for _ in 0..<150 {
            if engine.isPlaybackConfirmed {
                let backendReady = await Task { @PlaybackAudioActor in
                    backend.graph.masterVolume >= 0.99 && backend.incoming.isReadyForHandoff()
                }.value
                if backendReady { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // Pause and immediately seek within the 34ms micro-fade window.
        engine.pause()
        try await Task.sleep(for: .milliseconds(6))
        engine.seek(to: 2.0)
        _ = await engine.debugBackendState()

        let afterSeekRate = await Task { @PlaybackAudioActor in backend.player.rate }.value
        XCTAssertEqual(afterSeekRate, 0)

        // Direct backend advancePrepared(shouldContinuePlaying: true) while masterVolume == 0 in warm standby must fade back to 1.
        let advanced = await Task { @PlaybackAudioActor in
            backend.advancePrepared(expectedGeneration: 1, nextGeneration: 2, shouldContinuePlaying: true, sequence: 99)
        }.value
        XCTAssertTrue(advanced)
        var fadedIn = false
        for _ in 0..<80 {
            let vol = await Task { @PlaybackAudioActor in backend.graph.masterVolume }.value
            if vol >= 0.99 { fadedIn = true; break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(fadedIn, "advancePrepared(shouldContinuePlaying: true) from warm standby must ramp masterVolume back to 1")

        // Now verify pause + immediate seek exits warm standby cleanly after 3s timeout.
        await Task { @PlaybackAudioActor in
            backend.pause(generation: 2, sequence: 100)
        }.value
        try await Task.sleep(for: .milliseconds(6))
        await Task { @PlaybackAudioActor in
            backend.seek(to: 1.0, generation: 2, sequence: 101)
        }.value

        var enginePausedAfterSeek = false
        for _ in 0..<180 {
            let state = await Task { @PlaybackAudioActor in
                (backend.graph.engine.isRunning, backend.graph.masterVolume)
            }.value
            if !state.0 && state.1 == 1 {
                enginePausedAfterSeek = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(enginePausedAfterSeek, "flushPendingPauseIfNeeded during seek must schedule standby engine pause")
    }

    func testPauseDuringAutoMixDefersEffectResetUntilMicroFadeReachesSilence() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let songA = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("a.wav"), seconds: 6)
        let songB = try PlayerTestFixtures.silentAudio(at: dir.appendingPathComponent("b.wav"), seconds: 6)

        let backend = PlaybackAudioBackend { _, _, _, _, _ in
            AutoMixTransitionPlan(
                kind: .fallback,
                outgoingStartTime: 0.85,
                incomingStartTime: 0,
                duration: 2.5,
                outgoingEndPlaybackRate: 1,
                incomingStartPlaybackRate: 1
            )
        }
        let engine = LocalPlaybackEngine(backend: backend, activateSession: { true })
        defer { engine.shutdown() }
        engine.autoMixEnabled = true

        let resA = PlaybackResource(url: songA, songID: "local:a", entryID: UUID())
        let resB = PlaybackResource(url: songB, songID: "local:b", entryID: UUID())
        engine.load(resource: resA, next: resB, position: 0, autoplay: true)

        var enteredAutoMix = false
        for _ in 0..<200 {
            let active = await Task { @PlaybackAudioActor in
                backend.isCrossfading && backend.mixStartHostTime != nil && backend.graph.masterVolume >= 0.99
            }.value
            if active { enteredAutoMix = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(enteredAutoMix, "Expected AutoMix crossfade to become active")

        engine.pause()
        try await Task.sleep(for: .milliseconds(5))
        let midFade = await Task { @PlaybackAudioActor in
            (backend.graph.masterVolume, backend.mixStartHostTime != nil)
        }.value
        if midFade.0 > 0 {
            XCTAssertTrue(midFade.1, "AutoMix must not reset outgoing deck back to 100% while masterVolume is still audible")
        }

        var settled = false
        for _ in 0..<60 {
            let state = await Task { @PlaybackAudioActor in
                (backend.player.rate, backend.incoming.rate, backend.mixStartHostTime == nil, backend.graph.masterVolume)
            }.value
            if state.0 == 0 && state.1 == 0 && state.2 && state.3 == 0 {
                settled = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(settled, "AutoMix must tear down cleanly once pause micro-fade reaches silence")
    }
}

private final class ArtworkRequestBox: @unchecked Sendable {
    let artwork: MPMediaItemArtwork
    init(_ artwork: MPMediaItemArtwork) { self.artwork = artwork }
}
