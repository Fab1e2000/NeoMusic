import XCTest
@testable import NeoMusic

@MainActor
final class QueuePersistenceTests: XCTestCase {
    private func song(_ id: String, artwork: Artwork = .missing) -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album", albumArtist: "Artist",
                        trackNumber: 0, artwork: artwork)
    }

    func testAutoplayFollowsQueueReplacementRestartAndExplicitOff() async {
        let defaults = autoplayTestDefaults()
        func player() -> NowPlayingModel {
            let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults)
            model.recommendationOwner = { $0.id == "local" ? nil : "42" }
            model.fetchRecommendations = { [self] request in [song("rec-\(request.current.id)")] }
            return model
        }
        let model = player()
        model.play([song("first")], from: "A", shuffled: false)
        XCTAssertFalse(model.autoplaySelected)
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.play([song("local")], from: "Local", shuffled: false)
        XCTAssertFalse(model.canAutomaticallyContinue)
        XCTAssertTrue(model.autoplayPreferred)
        model.play([song("intro"), song("second")], startingAt: 1, from: "B")
        await model.recommendationTask?.value
        XCTAssertEqual(model.upcoming.map(\.id), ["rec-second"])
        model.clearQueue()
        let restarted = player()
        restarted.play([song("third")], from: "C", shuffled: false)
        await restarted.recommendationTask?.value
        XCTAssertEqual(restarted.upcoming.map(\.id), ["rec-third"])
        restarted.toggleAutomaticContinuation()
        XCTAssertTrue(restarted.upcoming.isEmpty)
        let disabled = player()
        disabled.play([song("fourth")], from: "D", shuffled: false)
        XCTAssertFalse(disabled.autoplayPreferred)
        XCTAssertNil(disabled.recommendationTask)
    }

    func testAutoplayMigratesOldQueueButRespectsExplicitOffOverStaleSnapshot() {
        let defaults = autoplayTestDefaults()
        let entries = [UUID(), UUID()]
        let token = PlaybackQueueContinuation(ownerID: "42", kind: .recommendations, autoplayMode: .similarSongs)
        let saved = NowPlayingModel.SavedQueue(ids: ["seed", "rec"], index: 0, elapsed: 0, repeatMode: .off,
            shuffled: false, source: "Album", entryIDs: entries, hasRecommendationBatch: true,
            recommendedEntries: [entries[1]], continuation: token)
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        let songs = [song("seed"), song("rec")]
        XCTAssertTrue(model.restoreQueue(songs: songs, restoredState: .success(saved)))
        XCTAssertTrue(defaults.bool(forKey: AppDefaultsKey.autoplayEnabled))
        XCTAssertTrue(model.autoplaySelected)
        model.toggleAutomaticContinuation()
        XCTAssertTrue(model.restoreQueue(songs: songs, restoredState: .success(saved)))
        XCTAssertFalse(model.autoplayPreferred)
        XCTAssertFalse(model.autoplaySelected)
        XCTAssertEqual(model.entryIDs, [entries[0]])
    }

    func testAutoplayPausesForRepeatOfflineAndIndependentStations() async {
        let model = NowPlayingModel(queue: [song("a"), song("b")], currentIndex: 0,
                                    isPlaying: false, defaults: autoplayTestDefaults())
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { [self] _ in [song("rec")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.cycleRepeat()
        XCTAssertEqual(model.repeatMode, .all)
        XCTAssertFalse(model.autoplaySelected)
        XCTAssertTrue(model.autoplayPreferred)
        XCTAssertEqual(model.upcoming.map(\.id), ["b"])
        model.cycleRepeat()
        XCTAssertNil(model.recommendationTask)
        model.cycleRepeat()
        await model.recommendationTask?.value
        XCTAssertEqual(model.upcoming.map(\.id), ["b", "rec"])
        model.recommendationsOffline = { true }
        model.autoplayAvailabilityChanged()
        XCTAssertFalse(model.canAutomaticallyContinue)
        XCTAssertFalse(model.autoplaySelected)
        model.recommendationsOffline = { false }
        model.autoplayAvailabilityChanged()
        await model.recommendationTask?.value
        XCTAssertEqual(model.upcoming.map(\.id), ["b", "rec"])
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .similarSongRoaming)
        model.play([song("radio")], from: "Radio", shuffled: false, continuation: station)
        XCTAssertEqual(model.continuation, station)
        XCTAssertNil(model.recommendationTask)
        XCTAssertTrue(model.autoplayPreferred)
        model.play([song("album")], from: "Album", shuffled: false)
        await model.recommendationTask?.value
        XCTAssertEqual(model.upcoming.map(\.id), ["rec"])
    }

    func testUnavailableAutoplaySwitchClearsWaitOnlyStoppingAnEndedTrack() throws {
        for ended in [false, true] {
            let model = NowPlayingModel(queue: [song("seed")], currentIndex: 0, isPlaying: true,
                                        defaults: autoplayTestDefaults())
            model.recommendationOwner = { _ in "42" }
            model.canRequestHeartRecommendations = { false }
            model.fetchRecommendations = { _ in [] }
            model.toggleAutomaticContinuation()
            let pending = try XCTUnwrap(model.pendingRecommendation)
            model.replenish(pending, true, ended)
            XCTAssertEqual(model.advanceAfterRecommendations, model.currentEntryID)

            model.autoplayMode = .heart

            XCTAssertEqual(model.isPlaying, !ended)
            XCTAssertNil(model.recommendationTask)
            XCTAssertNil(model.pendingRecommendation)
            XCTAssertNil(model.advanceAfterRecommendations)
            XCTAssertFalse(model.endedWaitingForRecommendations)
            XCTAssertTrue(model.autoplayPreferred)
        }
    }

    func testAutoplayRetriesNetworkFailureWithoutLosingSelection() async {
        let model = NowPlayingModel(queue: [song("seed")], currentIndex: 0, isPlaying: false,
                                    defaults: autoplayTestDefaults())
        model.recommendationOwner = { _ in "42" }
        var attempts = 0
        model.fetchRecommendations = { [self] _ in
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            return [song("recovered")]
        }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(model.autoplaySelected)
        XCTAssertEqual(model.upcoming.map(\.id), ["recovered"])
        model.play([song("next")], from: "More", shuffled: false)
        let pending = model.recommendationTask
        model.toggleAutomaticContinuation()
        await pending?.value
        XCTAssertTrue(model.upcoming.isEmpty)
        XCTAssertFalse(model.autoplayPreferred)
    }

    func testAutoplayUsesTailThenRecentTracksAndPersistsSelection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = NowPlayingModel(queue: ["a", "b", "c", "d", "e", "e", "local"].map { song($0) },
                                    currentIndex: 0, isPlaying: false, defaults: defaults)
        let source = NeoMusicPlaybackSource(model: model)
        XCTAssertEqual(model.autoplayMode, .similarSongs)
        model.recommendationOwner = { $0.id == "local" ? nil : "42" }
        var requests: [AutoplayRequest] = []
        model.fetchRecommendations = { request in
            requests.append(request)
            return [self.song("rec-\(requests.count)")]
        }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertEqual(requests.first?.seeds.map(\.id), ["e", "d", "c"])
        model.select(7)
        await model.recommendationTask?.value
        XCTAssertEqual(requests.last?.seeds.map(\.id), ["rec-1", "e", "d"])
        let current = model.currentEntryID
        for mode in [AutoplayMode.heart, .personalFM, .similarArtists] {
            model.autoplayMode = mode
            await model.recommendationTask?.value
            XCTAssertEqual(requests.last?.mode, mode)
            XCTAssertEqual(requests.last?.replacing, true)
            XCTAssertEqual(model.currentEntryID, current)
            XCTAssertEqual(model.upcoming.map(\.id), ["rec-\(requests.count)"])
            XCTAssertEqual(source.autoplaySubtitle, mode.queueSubtitle)
            XCTAssertEqual(NowPlayingModel(queue: [], currentIndex: 0, defaults: defaults).autoplayMode, mode)
            let token = try XCTUnwrap(model.continuation)
            let saved = try JSONEncoder().encode(token)
            XCTAssertEqual(try JSONDecoder().decode(PlaybackQueueContinuation.self, from: saved).autoplayMode, mode)
        }
    }

    func testAutoplaySwitchRetainsManualQueueAndIgnoresStaleResults() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = NowPlayingModel(queue: [song("seed"), song("album")], currentIndex: 0, isPlaying: false, defaults: defaults)
        model.recommendationOwner = { _ in "42" }
        let started = expectation(description: "waiting for FM")
        var reply: CheckedContinuation<[LibrarySongItem], Never>?
        model.fetchRecommendations = { request in
            switch request.mode {
            case .similarSongs: return [self.song("old")]
            case .heart: throw URLError(.notConnectedToInternet)
            case .personalFM: return await withCheckedContinuation { reply = $0; started.fulfill() }
            case .similarArtists: return [self.song("manual"), self.song("new")]
            }
        }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        let before = model.entryIDs
        model.autoplayMode = .heart
        await model.recommendationTask?.value
        XCTAssertEqual(model.entryIDs, before)
        XCTAssertEqual(model.continuation?.autoplayMode, .similarSongs)
        model.autoplayMode = .personalFM
        let pending = model.recommendationTask
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(model.entryIDs, before)
        model.appendLater([song("manual")])
        let manual = model.entryIDs[2]
        model.autoplayMode = .similarArtists
        await model.recommendationTask?.value
        reply?.resume(returning: [song("late")])
        await pending?.value
        XCTAssertEqual(model.queue.map(\.id), ["seed", "album", "manual", "new"])
        XCTAssertEqual(model.entryIDs[2], manual)
        XCTAssertEqual(model.continuation?.autoplayMode, .similarArtists)
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, [before[0], before[1], manual])
    }

    func testHomeHeartStationDoesNotFollowAutoplayPreference() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = NowPlayingModel(queue: [song("seed")], currentIndex: 0, isPlaying: false, defaults: defaults)
        model.recommendationOwner = { _ in "42" }
        model.canRequestHeartRecommendations = { false }
        XCTAssertTrue(model.canAutomaticallyContinue)
        model.autoplayMode = .heart
        XCTAssertFalse(model.canAutomaticallyContinue)
        model.canRequestHeartRecommendations = { true }
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .recommendations)
        model.play([song("seed"), song("next")], from: "心动模式", shuffled: false, continuation: station)
        model.autoplayMode = .personalFM
        XCTAssertNil(model.recommendationTask)
        model.fetchRecommendations = { request in
            XCTAssertEqual(request.mode, .heart)
            return [self.song("heart")]
        }
        model.replenish(station, false, false)
        await model.recommendationTask?.value
        XCTAssertEqual(model.queue.last?.id, "heart")
        XCTAssertEqual(model.continuation, station)
    }

    func testAutomaticRecommendationsRespectEntryOwnershipAndRepeat() async {
        let seed = song("seed"), original = song("original"), suggestion = song("suggestion")
        let model = NowPlayingModel(queue: [seed, original], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        model.recommendationOwner = { $0.id == "local" ? nil : "42" }
        model.fetchRecommendations = { item in
            XCTAssertEqual(item.current.id, seed.id)
            return [seed, suggestion, original, suggestion]
        }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertEqual(model.repeatMode, .off)
        XCTAssertEqual(model.current.id, seed.id)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.queue.map(\.id), ["seed", "original", "suggestion"])
        model.insertNext([suggestion])
        let manual = model.entryIDs[1]
        model.cycleRepeat()
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.repeatMode, .all)
        XCTAssertEqual(model.queue.map(\.id), ["seed", "suggestion", "original"])
        XCTAssertEqual(model.entryIDs[1], manual)
    }

    func testAutoplayFollowsLongQueueAndManualAdditionsAcrossShuffle() async {
        let originals = (0..<26).map { song("album-\($0)") }
        let model = NowPlayingModel(queue: originals, currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        let source = NeoMusicPlaybackSource(model: model)
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [originals[2], self.song("rec1"), self.song("rec2")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.appendLater([song("later")])
        model.insertNext([song("next")])
        let ordered = model.entryIDs
        XCTAssertEqual(source.upcomingQueueEntries.count, 29)
        XCTAssertEqual(source.upcomingQueueEntries.last?.song.id, "rec2")
        XCTAssertEqual(source.automaticContinuationStartID, ordered[28])
        XCTAssertEqual(model.queue[27].id, "later")
        XCTAssertEqual(model.queue[1].id, "next")
        model.isShuffled = true
        XCTAssertEqual(Set(model.entryIDs.suffix(2)), model.recommendedEntries)
        model.isShuffled = false
        XCTAssertEqual(model.entryIDs, ordered)
        source.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 28), toOffset: 0)
        XCTAssertEqual(model.entryIDs, ordered)
        source.moveUpcomingQueueItems(fromOffsets: IndexSet(integer: 28), toOffset: 27)
        XCTAssertEqual(source.automaticContinuationStartID, ordered[29])
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, Array(ordered.dropLast(2)))
        XCTAssertNil(source.automaticContinuationStartID)
    }

    func testLegacySuspendedQueueRestoresBeforeAutoplayWithoutChangingCurrentEntry() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        let ids = ["seed", "manual", "rec", "original", "original"]
        let entries = ids.map { _ in UUID() }
        let saved = NowPlayingModel.SavedQueue(ids: ids, index: 0, elapsed: 7, repeatMode: .off,
            shuffled: false, source: "Album", entryIDs: entries, userQueuedIDs: [entries[1]],
            suspendedCount: 2, hasRecommendationBatch: true, recommendedEntries: [entries[2]],
            continuation: PlaybackQueueContinuation(ownerID: "42", kind: .recommendations))
        XCTAssertTrue(model.restoreQueue(songs: Set(ids).map { song($0) }, restoredState: .success(saved)))
        XCTAssertEqual(model.currentEntryID, entries[0])
        XCTAssertEqual(model.entryIDs, [entries[0], entries[1], entries[3], entries[4], entries[2]])
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, [entries[0], entries[1], entries[3], entries[4]])
    }

    private func waitForPlayback(_ engine: LocalPlaybackEngine, on model: NowPlayingModel,
                                 songID: String) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !(model.current.id == songID && engine.isPlaybackConfirmed) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.current.id, songID)
        XCTAssertTrue(engine.isPlaybackConfirmed)
    }

    func testClosingAutoplayPreservesEachOriginalOccurrenceAlongsideManualDuplicates() async {
        let original = [song("a"), song("b"), song("b"), song("a")]
        let model = NowPlayingModel(queue: original, currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        let originalIDs = model.entryIDs
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [self.song("c")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.insertNext([song("b")])
        let manual = model.entryIDs[1]
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, [originalIDs[0], manual] + originalIDs.dropFirst())
        XCTAssertEqual(model.queue.map(\.id), ["a", "b", "b", "b", "a"])
    }

    func testAutoplayPreservesOriginalOccurrencesAcrossRestart() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("music.wav"), seconds: 12)
        let url = directory.appendingPathComponent("queue.json")
        let songs = [song("a"), song("b"), song("b")]
        let engine = LocalPlaybackEngine(activateSession: { true })
        let model = NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults(), makeAudioEngine: { engine })
        let originalIDs = model.entryIDs
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: model.defaults)
        defer { model.shutdownPlayback(); restored.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in file }, persistenceURL: url)
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in [self.song("b"), self.song("c"), self.song("d")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.select(1)
        model.togglePlayback()
        try await waitForPlayback(engine, on: model, songID: "b")
        model.togglePlayback()
        let consumed = model.entryIDs[1]
        XCTAssertEqual(consumed, originalIDs[1])
        model.insertNext([song("b")])
        let manual = model.entryIDs[2]
        await model.flushQueuePersistence()
        restored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: songs))
        restored.restoreOnlineIdentity(ownerID: "42")
        restored.toggleAutomaticContinuation()
        XCTAssertEqual(restored.entryIDs, [originalIDs[0], consumed, manual, originalIDs[2]])
        XCTAssertEqual(restored.queue.map(\.id), ["a", "b", "b", "b"])
        XCTAssertEqual(restored.entryIDs[restored.currentIndex], consumed)
    }

    func testNaturalHandoffPlaysOriginalBeforeRecommendations() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let opening = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("opening.wav"))
        let following = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("following.wav"), seconds: 10)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("b")], currentIndex: 0,
                                    isPlaying: false, elapsed: 0, defaults: autoplayTestDefaults(), makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        let originalIDs = model.entryIDs
        model.configurePlayback(resolveURL: { $0 == "a" ? opening : following },
                                persistenceURL: directory.appendingPathComponent("queue.json"))
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in ["b", "c", "d"].map { self.song($0) } }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertEqual(model.entryIDs[1], originalIDs[1])
        model.togglePlayback()
        try await waitForPlayback(engine, on: model, songID: "b")
        model.togglePlayback()
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, originalIDs)
    }

    func testPausedRecommendationPreservesOriginalsWhenRestoredAndClosed() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("music.wav"), seconds: 12)
        let url = directory.appendingPathComponent("queue.json")
        let songs = [song("a"), song("b"), song("b")]
        let model = NowPlayingModel(queue: songs, currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: model.defaults)
        defer { model.shutdownPlayback(); restored.shutdownPlayback() }
        let originalIDs = model.entryIDs
        model.configurePlayback(resolveURL: { _ in file }, persistenceURL: url)
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in ["b", "c", "d"].map { self.song($0) } }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.select(3)
        let selected = model.entryIDs[3]
        XCTAssertFalse(model.isPlaying)
        await model.flushQueuePersistence()
        restored.configurePlayback(resolveURL: { _ in file }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: songs))
        restored.restoreOnlineIdentity(ownerID: "42")
        XCTAssertTrue(restored.recommendedEntries.contains(selected))
        restored.toggleAutomaticContinuation()
        XCTAssertEqual(restored.entryIDs, originalIDs + [selected])
    }

    func testFailedRecommendationPreservesOriginals() async {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = NowPlayingModel(queue: [song("a"), song("b"), song("b")], currentIndex: 0, defaults: autoplayTestDefaults())
        defer { model.shutdownPlayback() }
        let originalIDs = model.entryIDs
        model.configurePlayback(resolveResource: { _ in throw URLError(.cannotOpenFile) },
                                persistenceURL: directory.appendingPathComponent("queue.json"))
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in ["b", "c", "d"].map { self.song($0) } }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.select(3)
        await model.waitForResourceResolution()
        let failed = model.entryIDs[3]
        XCTAssertNotNil(model.errorMessage)
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs, originalIDs + [failed])
    }

    func testTurningOffKeepsPlayingRecommendationAndDiscardsUnplayedOnes() async {
        let model = NowPlayingModel(queue: [song("seed"), song("original")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in ["a", "b", "c"].map { self.song($0) } }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.select(2)
        let playing = model.entryIDs[2]
        model.appendLater([song("manual")])
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.entryIDs[model.currentIndex], playing)
        XCTAssertEqual(model.queue.map(\.id), ["seed", "original", "a", "manual"])
    }

    func testRefillSkipsHistoryAndEmptyResponseRestoresSourceOrder() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try PlayerTestFixtures.silentAudio(at: directory.appendingPathComponent("music.wav"), seconds: 12)
        let engine = LocalPlaybackEngine(activateSession: { true })
        let model = NowPlayingModel(queue: ["seed", "b", "d"].map { song($0) }, currentIndex: 0,
                                    isPlaying: false, defaults: autoplayTestDefaults(), makeAudioEngine: { engine })
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in file }, persistenceURL: directory.appendingPathComponent("queue.json"))
        model.appendLater([song("manual")])
        model.recommendationOwner = { _ in "42" }
        var batches = [["manual", "b", "a"], ["seed", "b", "a", "c"], []]
        model.fetchRecommendations = { _ in batches.removeFirst().map { self.song($0) } }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        XCTAssertEqual(model.queue.map(\.id), ["seed", "b", "d", "manual", "a"])
        model.select(3)
        model.togglePlayback()
        try await waitForPlayback(engine, on: model, songID: "manual")
        await model.recommendationTask?.value
        XCTAssertEqual(model.queue.map(\.id), ["seed", "b", "d", "manual", "a", "c"])
        model.select(4)
        await model.recommendationTask?.value
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.queue.map(\.id), ["seed", "b", "d", "manual", "a"])
    }

    func testLocalSelectionAndQueueReplacementEndRecommendations() async {
        let seed = song("netease:42:1"), local = song("local")
        let model = NowPlayingModel(queue: [seed], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        model.appendLater([local])
        model.recommendationOwner = { $0.onlineOwnerID }
        model.fetchRecommendations = { _ in [self.song("netease:42:2")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        model.select(1)
        XCTAssertFalse(model.canAutomaticallyContinue)
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.queue, [seed, local])
        model.select(0)
        XCTAssertTrue(model.isAutomaticContinuationEnabled)
        let pending = model.recommendationTask
        model.play([local], from: "Local", shuffled: false)
        await pending?.value
        XCTAssertEqual(model.queue, [local])
        XCTAssertFalse(model.queueContinues)
    }

    func testRecommendationRestoreAndAccountChangeOnlyRemoveTaggedFutureEntries() async throws {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let seed = song("netease:42:1"), manual = song("netease:42:2")
        let model = NowPlayingModel(queue: [seed, manual], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: model.defaults)
        defer { model.shutdownPlayback(); restored.shutdownPlayback() }
        let originalEntries = model.entryIDs
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        model.recommendationOwner = { $0.onlineOwnerID }
        model.fetchRecommendations = { _ in [self.song("netease:42:3")] }
        model.toggleAutomaticContinuation()
        await model.recommendationTask?.value
        await model.flushQueuePersistence()
        restored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: [seed, manual]))
        restored.restoreOnlineIdentity(ownerID: "42")
        XCTAssertTrue(restored.isAutomaticContinuationEnabled)
        restored.restoreOnlineIdentity(ownerID: "43")
        XCTAssertFalse(restored.isAutomaticContinuationEnabled)
        XCTAssertEqual(restored.entryIDs, originalEntries)
    }

    func testRecommendationFailureAndLateAccountResponsePreserveQueue() async {
        let model = NowPlayingModel(queue: [song("seed"), song("original")], currentIndex: 0, isPlaying: false, defaults: autoplayTestDefaults())
        XCTAssertFalse(model.canAutomaticallyContinue)
        model.repeatMode = .one
        var unavailableCount = 0
        model.onRecommendationUnavailable = { unavailableCount += 1 }
        model.recommendationOwner = { _ in "42" }
        model.fetchRecommendations = { _ in throw URLError(.notConnectedToInternet) }
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.repeatMode, .off)
        await model.recommendationTask?.value
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.repeatMode, .off)
        XCTAssertEqual(unavailableCount, 1)
        let started = expectation(description: "fetch started")
        var reply: CheckedContinuation<[LibrarySongItem], Never>?
        model.fetchRecommendations = { _ in
            await withCheckedContinuation { reply = $0; started.fulfill() }
        }
        XCTAssertTrue(model.autoplayPreferred)
        model.resumePreferredAutoplay()
        let pending = model.recommendationTask
        await fulfillment(of: [started], timeout: 2)
        model.invalidateOnlinePlayback(ownerID: "43")
        XCTAssertEqual(pending?.isCancelled, true)
        reply?.resume(returning: [song("late")])
        await pending?.value
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.queue.map(\.id), ["seed", "original"])
        XCTAssertEqual(model.repeatMode, .off)
        XCTAssertEqual(unavailableCount, 1)
    }

    func testArtworkArrivalUpdatesOccurrencesWithoutSavingOrChangingPlaybackState() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let songs = [song("a"), song("b"), song("a"), song("missing")]
        let model = NowPlayingModel(queue: songs, currentIndex: 2, isPlaying: false, elapsed: 37)
        defer { model.shutdownPlayback() }
        model.repeatMode = .one
        model.reconcileAvailability(songs: [song("a"), song("b")])
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        let entries = model.entryIDs
        let staleMetadata = LibrarySongItem(id: "a", title: "Old title", artist: "Old artist", album: "Old album",
                                           albumArtist: "Old artist", trackNumber: 99, artwork: .favorites,
                                           isFavorite: true, favoriteAddedAt: Date(timeIntervalSince1970: 1),
                                           unavailabilityReason: "Old availability error")
        let replacements = ["a": staleMetadata,
                            "b": song("b", artwork: .playlist),
                            "outside": song("outside", artwork: .favorites)]

        let revision = model.queueRevision
        model.updateArtwork(replacements)
        XCTAssertEqual(model.queueRevision, revision)
        await model.flushQueuePersistence()

        XCTAssertEqual(model.queue.map(\.id), songs.map(\.id))
        var expectedA = songs[0]
        expectedA.artwork = .favorites
        XCTAssertEqual(model.queue[0], expectedA)
        XCTAssertEqual(model.queue[1], replacements["b"])
        XCTAssertEqual(model.queue[2], expectedA)
        XCTAssertEqual(model.queue[3], songs[3])
        XCTAssertEqual(model.current.title, "a")
        XCTAssertFalse(model.current.isFavorite)
        XCTAssertNil(model.current.favoriteAddedAt)
        XCTAssertNil(model.current.unavailabilityReason)
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.currentIndex, 2)
        XCTAssertEqual(model.elapsed, 37)
        XCTAssertEqual(model.repeatMode, .one)
        XCTAssertEqual(model.unavailableIDs, ["missing"])
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.hasAudioEngine)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path),
                       "Artwork-only updates must not enqueue a playback-state save")
    }

    func testSaveDefersFilesystemWorkAndFlushWaitsForCompleteSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let songs = (0..<512).map { song("track-\($0)") }
        let model = NowPlayingModel(queue: songs, currentIndex: 27, isPlaying: false, elapsed: 12)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)

        model.saveQueue()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path),
                       "Saving must return before performing filesystem work on the main actor")
        await model.flushQueuePersistence()

        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ids, songs.map(\.id))
        XCTAssertEqual(saved.index, 27)
        XCTAssertEqual(saved.elapsed, 12)
        XCTAssertEqual(saved.entryIDs, model.entryIDs)
        XCTAssertFalse(model.hasAudioEngine)
        XCTAssertNil(model.errorMessage)
    }

    func testProgressOnlyWritesSidecarAndRestoresOnlyMatchingSnapshotAndOccurrence() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("queue.json")
        let sidecar = url.appendingPathExtension("progress")
        let model = NowPlayingModel(queue: [song("a"), song("a")], currentIndex: 1, isPlaying: false, elapsed: 3)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        model.saveQueue()
        await model.flushQueuePersistence()
        let base = try Data(contentsOf: url)
        model.elapsed = 17
        await model.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.elapsed, 17)
        let progress = try Data(contentsOf: sidecar)
        var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: progress) as? [String: Any])
        invalid["entryID"] = model.entryIDs[0].uuidString
        try JSONSerialization.data(withJSONObject: invalid).write(to: sidecar)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.elapsed, 3)
        try progress.write(to: sidecar)
        model.repeatMode = .one
        model.elapsed = 24
        await model.flushQueuePersistence()
        XCTAssertNotEqual(try Data(contentsOf: url), base)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.elapsed, 24)
    }

    func testRapidChangesPersistLatestSnapshotAndRestoreQueueOccurrences() async throws {
        let suite = "QueuePersistenceTests.AutoMix.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppDefaultsKey.autoMixEnabled)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let songs = [song("a"), song("a"), song("b"), song("c")]
        let model = NowPlayingModel(queue: songs, currentIndex: 1, isPlaying: false, defaults: defaults)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        let originalEntries = model.entryIDs

        for position in 1...30 { model.elapsed = Double(position) }
        model.repeatMode = .one
        model.isShuffled = true
        model.appendLater([song("a")])
        let manualEntry = try XCTUnwrap(model.entryIDs.last)
        model.toggleCrossfade()
        model.sourceTitle = "Saved collection"
        model.elapsed = 42.5
        model.saveQueue()
        await model.flushQueuePersistence()

        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ids, model.queue.map(\.id))
        XCTAssertEqual(saved.entryIDs, model.entryIDs)
        XCTAssertEqual(saved.originalOrder, originalEntries + [manualEntry])
        XCTAssertEqual(saved.userQueuedIDs, [manualEntry])
        XCTAssertEqual(saved.index, 1)
        XCTAssertEqual(saved.elapsed, 42.5)
        XCTAssertEqual(saved.repeatMode, .one)
        XCTAssertTrue(saved.shuffled)
        XCTAssertEqual(saved.crossfadeEnabled, false)
        XCTAssertEqual(saved.source, "Saved collection")
        XCTAssertNil(model.errorMessage)

        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults)
        defer { restored.shutdownPlayback() }
        restored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: songs))
        XCTAssertEqual(restored.queue.map(\.id), saved.ids)
        XCTAssertEqual(restored.entryIDs, saved.entryIDs)
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.elapsed, 42.5)
        XCTAssertEqual(restored.repeatMode, .one)
        XCTAssertTrue(restored.isShuffled)
        XCTAssertTrue(restored.isAutoMixEnabled)
        XCTAssertTrue(restored.isCrossfadeEnabled)
        XCTAssertTrue(restored.hasUserQueuedUpcoming)
        XCTAssertEqual(restored.sourceTitle, "Saved collection")
        XCTAssertFalse(restored.isPlaying)
        XCTAssertFalse(restored.hasAudioEngine)
    }

    func testTurningOffRestoredShuffleRecoversOriginalOrderOfDuplicateEntries() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let songs = [song("past"), song("current"), song("duplicate"), song("next"), song("duplicate")]
        let original = songs.map { _ in UUID() }
        let shuffled = [original[0], original[1], original[4], original[2], original[3]]
        let saved = NowPlayingModel.SavedQueue(ids: ["past", "current", "duplicate", "duplicate", "next"],
            index: 1, elapsed: 23, repeatMode: .off, shuffled: true, source: nil,
            entryIDs: shuffled, originalOrder: original, userQueuedIDs: [original[4]])
        try AtomicJSONStore.write(saved, to: url)

        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(model.restoreQueue(songs: songs))
        XCTAssertTrue(model.isShuffled)
        XCTAssertEqual(model.entryIDs, shuffled)

        model.isShuffled = false
        await model.flushQueuePersistence()

        XCTAssertEqual(model.entryIDs, original)
        XCTAssertEqual(model.queue.map(\.id), songs.map(\.id))
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 23)
        XCTAssertFalse(model.isPlaying)
        let updated = try XCTUnwrap(PlaybackQueuePersistence.load(from: url))
        XCTAssertFalse(updated.shuffled)
        XCTAssertEqual(updated.entryIDs, original)
        XCTAssertEqual(updated.userQueuedIDs, [original[4]])
    }

    func testSnapshotRestoresLocalDisplayBeforeCatalogWithoutStartingPlayback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cover = root.appendingPathComponent("artwork.image")
        let song = LibrarySongItem(id: "Album/Track.flac", title: "Saved title", artist: "Saved artist", album: "Saved album",
            albumArtist: "Album artist", trackNumber: 4, artwork: .file(cover), albumDirectory: "Album", discNumber: 2,
            artworkData: Data(repeating: 1, count: 100_000), artworkURL: cover,
            artworkBackdrop: .init(red: 0.1, green: 0.2, blue: 0.3), duration: 321, addedOrder: 9,
            onlineAlbumID: nil, artistReferences: [.init(id: "artist:1", name: "Saved artist")])
        let url = root.appendingPathComponent("queue.json")
        let first = NowPlayingModel(queue: [song, song], currentIndex: 1, isPlaying: false, elapsed: 45)
        defer { first.shutdownPlayback() }
        first.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        first.saveQueue()
        await first.flushQueuePersistence()
        let data = try Data(contentsOf: url)
        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: data)
        XCTAssertEqual(saved.songs?.count, 1, "Duplicate queue occurrences share one metadata record")
        XCTAssertLessThan(data.count, 4_000, "Queue metadata must not embed artwork bytes")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("artworkData"))
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { restored.shutdownPlayback() }
        var resolutions = 0
        restored.configurePlayback(resolveURL: { _ in resolutions += 1; return nil }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: [], restoredState: .success(saved)))
        XCTAssertEqual(restored.queue.map(\.title), [song.title, song.title])
        XCTAssertEqual(restored.current.artist, song.artist)
        XCTAssertEqual(restored.current.album, song.album)
        XCTAssertEqual(restored.current.duration, 321)
        XCTAssertEqual(restored.current.artworkURL, cover)
        XCTAssertEqual(restored.current.artwork, .file(cover))
        XCTAssertEqual(restored.current.artworkBackdrop, song.artworkBackdrop)
        XCTAssertEqual(restored.current.artistReferences, song.artistReferences)
        XCTAssertNil(restored.current.artworkData)
        XCTAssertEqual(restored.entryIDs, first.entryIDs)
        XCTAssertEqual(restored.currentIndex, 1)
        XCTAssertEqual(restored.elapsed, 45)
        XCTAssertTrue(restored.unavailableIDs.isEmpty)
        XCTAssertFalse(restored.isPlaying)
        XCTAssertFalse(restored.hasAudioEngine)
        XCTAssertEqual(resolutions, 0)
        restored.reconcileAvailability(songs: [])
        XCTAssertEqual(restored.unavailableIDs, [song.id], "A completed local scan still detects removed files")
    }

    func testSnapshotOmitsRemoteURLsAndOldQueueFormatRemainsReadable() throws {
        var source = song("netease:12:34", artwork: .file(URL(string: "https://example.com/temporary?token=private")!))
        source.artworkURL = URL(string: "https://example.com/temporary?token=private")!
        source.artworkData = Data(repeating: 7, count: 100_000)
        source.onlineAlbumID = 42
        source.artistReferences = [.init(id: "artist:8", name: "Artist")]
        let metadata = PlaybackSongSnapshot(source)
        let encoded = try JSONEncoder().encode(metadata)
        XCTAssertNil(metadata.artworkURL)
        XCTAssertNil(metadata.song.artworkURL)
        XCTAssertEqual(metadata.song.artwork, .missing)
        XCTAssertNil(metadata.song.artworkData)
        XCTAssertEqual(metadata.onlineOwnerID, "12")
        XCTAssertEqual(metadata.song.onlineAlbumID, 42)
        XCTAssertEqual(metadata.song.artistReferences, source.artistReferences)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("https:"))
        let legacy = Data(#"{"ids":["missing.flac","missing.flac"],"index":1,"elapsed":19,"repeatMode":"one","shuffled":true}"#.utf8)
        let state = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: legacy)
        XCTAssertNil(state.songs)
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: URL.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(state)))
        XCTAssertEqual(model.queue.map(\.id), state.ids)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 19)
        XCTAssertEqual(model.unavailableIDs, ["missing.flac"])
        XCTAssertFalse(model.hasAudioEngine)
    }

    func testContinuationPersistsAndLegacyTitleRestoresAsFiniteQueue() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let original = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { original.shutdownPlayback(); restored.shutdownPlayback() }
        let continuation = PlaybackQueueContinuation(ownerID: "42")
        original.play([song("netease:42:1"), song("netease:42:1")], from: "Radio", shuffled: false, continuation: continuation)
        original.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        original.saveQueue()
        await original.flushQueuePersistence()
        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.continuation, continuation)
        restored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(restored.restoreQueue(songs: [], restoredState: .success(saved)))
        XCTAssertEqual(restored.continuation, continuation)
        XCTAssertEqual(restored.entryIDs, original.entryIDs)
        restored.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(restored.continuation, continuation)
        let legacy = Data(#"{"ids":["local","local"],"index":1,"elapsed":19,"repeatMode":"all","shuffled":false,"source":"私人漫游"}"#.utf8)
        let oldState = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: legacy)
        XCTAssertTrue(restored.restoreQueue(songs: [song("local")], restoredState: .success(oldState)))
        XCTAssertNil(restored.continuation)
        XCTAssertFalse(restored.queueContinues)
        restored.skipForward()
        XCTAssertEqual(restored.currentIndex, 0)
    }

    func testProgressSavesReuseQueueRevisionAndMetadataChangesPersist() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let originalSong = song("a")
        let model = NowPlayingModel(queue: [originalSong, originalSong, song("b")], currentIndex: 1, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        model.saveQueue()
        let revision = model.queueRevision
        for position in 1...10 { model.elapsed = Double(position) }
        await model.flushQueuePersistence()
        XCTAssertEqual(model.queueRevision, revision)
        var saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.elapsed, 10)
        XCTAssertEqual(saved.ids, ["a", "a", "b"])
        XCTAssertEqual(saved.songs?.count, 2)
        XCTAssertEqual(saved.entryIDs, model.entryIDs)
        var changed = originalSong
        changed.isFavorite = true
        changed.favoriteAddedAt = Date(timeIntervalSince1970: 42)
        changed.artworkURL = root.appendingPathComponent("cover.jpg")
        changed.artwork = .file(changed.artworkURL!)
        model.reconcileAvailability(songs: [changed, song("b")])
        XCTAssertGreaterThan(model.queueRevision, revision)
        model.elapsed = 11
        await model.flushQueuePersistence()
        saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        let metadata = try XCTUnwrap(saved.songs?.first { $0.id == "a" })
        XCTAssertTrue(metadata.isFavorite)
        XCTAssertEqual(metadata.favoriteAddedAt, changed.favoriteAddedAt)
        XCTAssertEqual(metadata.artworkURL, changed.artworkURL)
        XCTAssertEqual(saved.entryIDs, model.entryIDs)
    }

    func testChangingOnlyOwnershipOrUserQueueWritesNewSnapshot() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let persistence = PlaybackQueuePersistence()
        let content = UUID()
        let entry = UUID()
        var state = NowPlayingModel.SavedQueue(ids: ["a"], index: 0, elapsed: 5, repeatMode: .off,
                                                shuffled: false, source: "Playlist", sourceOwnerID: "12",
                                                entryIDs: [entry], userQueuedIDs: [entry])
        try await persistence.save(state, contentID: content, to: url)
        state.userQueuedIDs = []
        try await persistence.save(state, contentID: content, to: url)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.userQueuedIDs, [])
        state.sourceOwnerID = "42"
        try await persistence.save(state, contentID: content, to: url)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.sourceOwnerID, "42")
        state.sourceOwnerID = nil
        try await persistence.save(state, contentID: content, to: url)
        state.sourceIsLocal = true
        try await persistence.save(state, contentID: content, to: url)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.sourceIsLocal, true)
        XCTAssertNil(try PlaybackQueuePersistence.load(from: url)?.sourceOwnerID)
    }

    func testFailedProgressWritePreservesPreviousAtomicSnapshot() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let progress = url.appendingPathExtension("progress")
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false, elapsed: 5)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        model.saveQueue(immediate: true)
        await model.flushQueuePersistence()
        let base = try Data(contentsOf: url)

        try FileManager.default.createDirectory(at: progress, withIntermediateDirectories: false)
        model.elapsed = 8
        await model.flushQueuePersistence()
        XCTAssertNotNil(model.queuePersistenceError)
        XCTAssertEqual(try Data(contentsOf: url), base)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.elapsed, 5)
        try FileManager.default.removeItem(at: progress)
        model.saveQueue(immediate: true)
        await model.flushQueuePersistence()
        XCTAssertNil(model.queuePersistenceError)
        XCTAssertEqual(try PlaybackQueuePersistence.load(from: url)?.elapsed, 8)
    }

    func testUnreadableQueueIsPreservedUntilAnExplicitQueueEdit() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let corrupt = Data(#"{"ids":["track-a"],"index":"#.utf8)
        try AtomicJSONStore.writeData(corrupt, to: url)
        let replacement = song("replacement")
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)

        XCTAssertFalse(model.restoreQueue(songs: [replacement]))
        model.repeatMode = .one
        model.saveQueue(immediate: true)
        await model.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), corrupt)

        model.appendLater([replacement])
        await model.flushQueuePersistence()
        let saved = try XCTUnwrap(PlaybackQueuePersistence.load(from: url))
        XCTAssertEqual(saved.ids, [replacement.id])
        XCTAssertEqual(saved.entryIDs, model.entryIDs)
        XCTAssertEqual(saved.repeatMode, .one)
        XCTAssertNil(model.queuePersistenceError)
    }

    func testWriteFailureIsObservableAndNextSaveCanRecover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("state")
        let sentinel = Data("occupied by a file".utf8)
        try sentinel.write(to: directory)
        let url = directory.appendingPathComponent("queue.json")
        let model = NowPlayingModel(queue: [song("a")], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)

        model.elapsed = 5
        await model.flushQueuePersistence()
        XCTAssertNotNil(model.queuePersistenceError)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: directory), sentinel)

        try FileManager.default.removeItem(at: directory)
        model.errorMessage = "Existing playback error"
        model.elapsed = 19
        await model.flushQueuePersistence()
        let saved = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.ids, ["a"])
        XCTAssertEqual(saved.elapsed, 19)
        XCTAssertNil(model.queuePersistenceError)
        XCTAssertEqual(model.errorMessage, "Existing playback error")
    }

    func testRestoringRoamingQueueNormalizesRepeatAllToOff() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let track = song("netease:42:1")

        let roamingKinds: [PlaybackQueueContinuation.Kind?] = [nil, .similarArtistRoaming, .similarSongRoaming]
        for kind in roamingKinds {
            let continuation = PlaybackQueueContinuation(ownerID: "42", kind: kind, sourceIDs: kind == nil ? nil : [10])
            let saved = NowPlayingModel.SavedQueue(
                ids: [track.id],
                index: 0,
                elapsed: 12,
                repeatMode: .all,
                shuffled: false,
                source: "漫游",
                continuation: continuation
            )
            let restored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
            defer { restored.shutdownPlayback() }
            restored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
            XCTAssertTrue(restored.restoreQueue(songs: [track], restoredState: .success(saved)))
            XCTAssertEqual(restored.continuation, continuation)
            XCTAssertTrue(restored.isRoamingContinuation)
            XCTAssertEqual(restored.repeatMode, .off)
        }

        let finiteSaved = NowPlayingModel.SavedQueue(
            ids: ["local"],
            index: 0,
            elapsed: 5,
            repeatMode: .all,
            shuffled: false,
            source: "Album",
            continuation: nil
        )
        let finiteRestored = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { finiteRestored.shutdownPlayback() }
        finiteRestored.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(finiteRestored.restoreQueue(songs: [song("local")], restoredState: .success(finiteSaved)))
        XCTAssertFalse(finiteRestored.isRoamingContinuation)
        XCTAssertEqual(finiteRestored.repeatMode, .all)
    }
}
