import XCTest
@testable import NeoMusic

extension QueuePersistenceTests {
    func testAutoplayFollowsQueueReplacementRestartAndExplicitOff() async {
        let defaults = autoplayTestDefaults()
        func player() -> NowPlayingModel {
            let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, defaults: defaults)
            model.configureContinuation(StubPlaybackContinuationProvider(
                owner: { $0.id == "local" ? nil : "42" },
                fetch: { [self] request in [song("rec-\(request.current.id)")] }
            ))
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
        var offline = false
        model.configureContinuation(StubPlaybackContinuationProvider(
            offline: { offline },
            owner: { _ in "42" },
            fetch: { [self] _ in [song("rec")] }
        ))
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
        offline = true
        model.autoplayAvailabilityChanged()
        XCTAssertFalse(model.canAutomaticallyContinue)
        XCTAssertFalse(model.autoplaySelected)
        offline = false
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
            model.configureContinuation(StubPlaybackContinuationProvider(
                heartAllowed: { false },
                owner: { _ in "42" },
                fetch: { _ in [] }
            ))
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
        var attempts = 0
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { [self] _ in
                attempts += 1
                if attempts == 1 { throw URLError(.timedOut) }
                return [song("recovered")]
            }
        ))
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

    func testAutoplayRetryUsesLatestTrackAtQueueEnd() async throws {
        let model = NowPlayingModel(queue: [song("first"), song("last")], currentIndex: 0,
                                    isPlaying: false, defaults: autoplayTestDefaults())
        let failed = expectation(description: "Initial recommendation timed out")
        var requested: [String] = []
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { request in
                requested.append(request.current.id)
                if requested.count == 1 {
                    failed.fulfill()
                    throw URLError(.timedOut)
                }
                return [self.song("recovered")]
            }
        ))
        model.toggleAutomaticContinuation()
        await fulfillment(of: [failed], timeout: 3)
        model.select(1)
        await model.recommendationTask?.value
        XCTAssertEqual(requested, ["first", "last"])
        XCTAssertTrue(model.autoplaySelected)
        XCTAssertNotNil(model.tailContinuation)
        XCTAssertEqual(model.upcoming.map(\.id), ["recovered"])
    }

    func testAutoplayUsesTailThenRecentTracksAndPersistsSelection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = NowPlayingModel(queue: ["a", "b", "c", "d", "e", "e", "local"].map { song($0) },
                                    currentIndex: 0, isPlaying: false, defaults: defaults)
        let source = NeoMusicPlaybackSource(model: model)
        XCTAssertEqual(model.autoplayMode, .similarSongs)
        var requests: [AutoplayRequest] = []
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { $0.id == "local" ? nil : "42" },
            fetch: { request in
                requests.append(request)
                return [self.song("rec-\(requests.count)")]
            }
        ))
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
        let started = expectation(description: "waiting for FM")
        var reply: CheckedContinuation<[LibrarySongItem], Never>?
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { request in
                switch request.mode {
                case .similarSongs: return [self.song("old")]
                case .heart: throw URLError(.notConnectedToInternet)
                case .personalFM: return await withCheckedContinuation { reply = $0; started.fulfill() }
                case .similarArtists: return [self.song("manual"), self.song("new")]
                }
            }
        ))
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
        var heartAllowed = false
        var fetchHandler: (@MainActor (AutoplayRequest) async throws -> [LibrarySongItem])?
        model.configureContinuation(StubPlaybackContinuationProvider(
            heartAllowed: { heartAllowed },
            owner: { _ in "42" },
            fetch: { request in
                guard let fetchHandler else { return [] }
                return try await fetchHandler(request)
            }
        ))
        XCTAssertTrue(model.canAutomaticallyContinue)
        model.autoplayMode = .heart
        XCTAssertFalse(model.canAutomaticallyContinue)
        heartAllowed = true
        let station = PlaybackQueueContinuation(ownerID: "42", kind: .recommendations)
        model.play([song("seed"), song("next")], from: "心动模式", shuffled: false, continuation: station)
        model.autoplayMode = .personalFM
        XCTAssertNil(model.recommendationTask)
        fetchHandler = { request in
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { $0.id == "local" ? nil : "42" },
            fetch: { item in
                XCTAssertEqual(item.current.id, seed.id)
                return [seed, suggestion, original, suggestion]
            }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in [originals[2], self.song("rec1"), self.song("rec2")] }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in [self.song("c")] }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in [self.song("b"), self.song("c"), self.song("d")] }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in ["b", "c", "d"].map { self.song($0) } }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in ["b", "c", "d"].map { self.song($0) } }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in ["b", "c", "d"].map { self.song($0) } }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in ["a", "b", "c"].map { self.song($0) } }
        ))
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
        var batches = [["manual", "b", "a"], ["seed", "b", "a", "c"], []]
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { _ in batches.removeFirst().map { self.song($0) } }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { $0.onlineOwnerID },
            fetch: { _ in [self.song("netease:42:2")] }
        ))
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
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { $0.onlineOwnerID },
            fetch: { _ in [self.song("netease:42:3")] }
        ))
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
        var fetchHandler: @MainActor (AutoplayRequest) async throws -> [LibrarySongItem] = { _ in
            throw URLError(.notConnectedToInternet)
        }
        model.configureContinuation(StubPlaybackContinuationProvider(
            owner: { _ in "42" },
            fetch: { try await fetchHandler($0) },
            onUnavailable: { unavailableCount += 1 }
        ))
        model.toggleAutomaticContinuation()
        XCTAssertEqual(model.repeatMode, .off)
        await model.recommendationTask?.value
        XCTAssertFalse(model.isAutomaticContinuationEnabled)
        XCTAssertEqual(model.repeatMode, .off)
        XCTAssertEqual(unavailableCount, 1)
        let started = expectation(description: "fetch started")
        var reply: CheckedContinuation<[LibrarySongItem], Never>?
        fetchHandler = { _ in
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
}
