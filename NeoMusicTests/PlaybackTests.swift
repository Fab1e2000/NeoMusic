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

    func testOfflinePlaylistHistoryPreservesCanonicalIdentityAndOwnerIsolation() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("history.wav"), seconds: 10)
        let cachedStream = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("cached-stream.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        defer { player.shutdownPlayback() }
        let downloaded = song("netease:42:7")
        let onlineOnly = song("netease:42:8")
        let local = song("another.wav")
        player.configurePlayback(resolveResource: { PlaybackResource(url: $0 == onlineOnly.id ? cachedStream : file) },
                                 persistenceURL: directory.appendingPathComponent("queue.json"))
        player.configureOfflineSongs {
            $0 == downloaded.id ? downloaded : nil
        }
        player.restoreOnlineIdentity(ownerID: "42")
        player.play([onlineOnly], from: "Online playlist", shuffled: false)
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == onlineOnly.id }

        // Signed-in owner playing an offline-backed song records the canonical online ID (never a raw file path).
        player.requestPlay([downloaded, local], from: "Downloaded playlist", shuffled: false)
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == downloaded.id }
        player.skipForward()
        try await waitForTrackHistory { player.recentlyPlayedSongs.first?.id == local.id }

        XCTAssertEqual(player.playbackHistory.map(\.song.id), [onlineOnly.id, downloaded.id])
        XCTAssertEqual(player.recentlyPlayedSongs.map(\.id), [local.id, downloaded.id, onlineOnly.id])

        // Logging out to Guest hides owner 42's online/downloaded history while keeping pure local history.
        player.invalidateOnlinePlayback(ownerID: nil)
        XCTAssertTrue(player.playbackHistory.isEmpty)
        XCTAssertEqual(player.recentlyPlayedSongs.map(\.id), [local.id])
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

        let state = PlayerState(source: source)

        // Default: both transitions off, style defaults to AutoMix, crossfade duration defaults to 4s.
        XCTAssertFalse(model.isSongTransitionEnabled)
        XCTAssertEqual(model.songTransitionStyle, .autoMix)
        XCTAssertEqual(model.crossfadeDuration, 4)
        XCTAssertFalse(engine.autoMixEnabled)
        XCTAssertFalse(engine.crossfadeEnabled)
        XCTAssertFalse(source.isCrossfadeEnabled)
        XCTAssertEqual(state.crossfadeAccessibilityLabel, "AutoMix 智能衔接")

        // Switch style to conservative crossfade and enable via Settings master toggle.
        model.songTransitionStyle = .crossfade
        model.crossfadeDuration = 7
        model.isSongTransitionEnabled = true
        XCTAssertTrue(source.isCrossfadeEnabled)
        XCTAssertEqual(state.crossfadeAccessibilityLabel, "交叉淡化")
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

    func testLyricsControlsAutoHideSettingsDefaultsAndClamping() {
        XCTAssertTrue(LyricsControlsAutoHideSettings.defaultEnabled)
        XCTAssertEqual(LyricsControlsAutoHideSettings.defaultDuration, 4)
        XCTAssertEqual(LyricsControlsAutoHideSettings.durationRange, 2...15)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(0), 2)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(1.4), 2)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(6.6), 7)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(99), 15)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(.nan), 4)
        XCTAssertEqual(LyricsControlsAutoHideSettings.clampedDuration(.infinity), 4)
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            supportsRecommendations: false,
            replenish: { identity, advance, ended in
                XCTAssertEqual(identity, continuation)
                XCTAssertFalse(ended)
                if advance { advanceRequests += 1 }
            }
        ))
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
        let suite = "PlaybackTests.RepeatConfirm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 1, defaults: defaults)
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            supportsRecommendations: false,
            replenish: { identity, advance, ended in
                XCTAssertEqual(identity, continuation)
                askedToAdvance = advance
                XCTAssertFalse(ended)
            }
        ))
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
}
