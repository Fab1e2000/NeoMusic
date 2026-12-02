import XCTest
@testable import NeoMusic

@MainActor
final class DownloadedPlaybackTests: XCTestCase {
    func testRemapPreservesDuplicateEntriesManualQueueProgressAndPendingRequest() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let local = song("网易云/Album/song.flac"), online = song("netease:12:34")
        let model = NowPlayingModel(queue: [local, online, local], currentIndex: 2, isPlaying: false, elapsed: 17)
        defer { model.shutdownPlayback() }
        let file = directory.appendingPathComponent("queue.json")
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: file)
        model.insertNext([local])
        let entries = model.entryIDs
        let collection = PlaybackCollectionReference(kind: .localPlaylist, id: "saved-playlist", ownerID: nil, title: "Saved playlist")
        var started = false
        model.requestPlay([local, online, local], startingAt: 1, from: "Pending", collection: collection, onStarted: { started = true })
        let pendingID = try XCTUnwrap(model.pendingPlay?.id)

        model.remapSongReferences([local.id: online])
        XCTAssertEqual(model.queue.map(\.id), Array(repeating: online.id, count: 4))
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.currentIndex, 2)
        XCTAssertEqual(model.elapsed, 17)
        XCTAssertFalse(model.isPlaying)
        XCTAssertTrue(model.hasUserQueuedUpcoming)
        XCTAssertEqual(model.pendingPlay?.id, pendingID)
        XCTAssertEqual(model.pendingPlay?.songs.map(\.id), Array(repeating: online.id, count: 3))
        XCTAssertEqual(model.pendingPlay?.startingIndex, 1)
        XCTAssertEqual(model.pendingPlay?.collection, collection)
        XCTAssertEqual(model.pendingPlay?.source, "Pending")
        XCTAssertFalse(started)
        let revision = model.queueRevision
        model.remapSongReferences([local.id: online, online.id: song(online.id)])
        XCTAssertEqual(model.queueRevision, revision)
        await model.flushQueuePersistence()
        let persisted = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: file))
        XCTAssertEqual(persisted.ids, model.queue.map(\.id))
        XCTAssertEqual(persisted.entryIDs, entries)
        XCTAssertEqual(persisted.elapsed, 17)
        XCTAssertEqual(persisted.userQueuedIDs, [entries[3]])

        model.confirmPendingPlay()
        XCTAssertTrue(started)
        XCTAssertEqual(model.queue.map(\.id), Array(repeating: online.id, count: 3))
        XCTAssertEqual(model.currentIndex, 1)
        await model.flushQueuePersistence()
    }

    func testRemapRetainsLoadedAudioWithoutResolvingAgain() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("download.wav")
        try PlayerTestFixtures.silentAudio(at: file, seconds: 10)
        let local = song("网易云/Album/song.flac"), online = song("netease:12:34")
        let model = NowPlayingModel(queue: [local], currentIndex: 0, isPlaying: false, elapsed: 2)
        defer { model.shutdownPlayback() }
        model.repeatMode = .off
        var requests = 0
        model.configurePlayback(resolveResource: { _ in
            requests += 1
            return PlaybackResource(url: file)
        }, persistenceURL: directory.appendingPathComponent("queue.json"))
        model.startCurrent(at: 2)
        await model.waitForResourceResolution()
        for _ in 0..<40 where model.elapsed < 1.9 { try await Task.sleep(for: .milliseconds(50)) }
        let elapsed = model.elapsed, entries = model.entryIDs
        XCTAssertTrue(model.hasAudioEngine)

        model.remapSongReferences([local.id: online])
        XCTAssertEqual(model.elapsed, elapsed)
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertTrue(model.hasAudioEngine)
        XCTAssertEqual(requests, 1)
        model.togglePlayback()
        for _ in 0..<40 where model.elapsed <= elapsed + 0.1 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(model.isPlaying)
        XCTAssertNil(model.errorMessage)
        await model.flushQueuePersistence()
    }

    func testOfflineMetadataRestoresBeforeAccountWithoutChangingQueueIdentity() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("queue.json")
        let track = song("netease:12:34")
        let entries = [UUID(), UUID()]
        let saved = NowPlayingModel.SavedQueue(ids: [track.id, track.id], index: 1, elapsed: 24,
            repeatMode: .one, shuffled: true, entryIDs: entries)
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: file)
        model.configureOfflineSongs { $0 == track.id ? track : nil }

        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(saved)))
        XCTAssertEqual(model.current.title, track.title)
        XCTAssertEqual(model.current.artwork, track.artwork)
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 24)
        XCTAssertTrue(model.hasOfflineCurrentSong)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertFalse(model.hasAudioEngine)
        XCTAssertFalse(model.isPlaying)

        model.restoreOnlineIdentity(ownerID: nil)
        model.reconcileAvailability(songs: [])
        XCTAssertEqual(model.queue.map(\.id), saved.ids)
        XCTAssertEqual(model.current.title, track.title)
        XCTAssertTrue(model.hasOfflineCurrentSong)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        await model.flushQueuePersistence()
        let persisted = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: file))
        XCTAssertEqual(persisted.songs?.first?.title, track.title)
        XCTAssertEqual(persisted.elapsed, 24)
    }

    func testAccountSwitchPreservesDownloadedSongAndInvalidatesOnlyRemoteSong() {
        let downloaded = song("netease:12:34"), remote = song("netease:12:35")
        let model = NowPlayingModel(queue: [downloaded, remote, downloaded], currentIndex: 0, isPlaying: true, elapsed: 8)
        defer { model.shutdownPlayback() }
        model.configureOfflineSongs { $0 == downloaded.id ? downloaded : nil }
        let entries = model.entryIDs
        model.restoreOnlineIdentity(ownerID: "99")
        model.reconcileAvailability(songs: [])

        XCTAssertEqual(model.current, downloaded)
        XCTAssertEqual(model.queue[2], downloaded)
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.elapsed, 8)
        XCTAssertEqual(model.unavailableIDs, [remote.id])
        XCTAssertTrue(model.isPlaying)
        XCTAssertNil(model.errorMessage)
    }

    func testOnlineArtworkUpdatesKeepDownloadedCoverUntilLocalFileIsRemoved() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloadedCover = directory.appendingPathComponent("downloaded.image")
        let onlineCover = directory.appendingPathComponent("online.image")
        try Data([1, 2, 3]).write(to: downloadedCover)
        try Data([4, 5, 6]).write(to: onlineCover)
        var downloaded = song("netease:12:34")
        downloaded.artwork = .file(downloadedCover)
        downloaded.artworkURL = downloadedCover
        downloaded.artworkBackdrop = .init(red: 0.2, green: 0.3, blue: 0.4)
        let offline = downloaded
        var offlineAvailable = true
        let model = NowPlayingModel(queue: [downloaded, downloaded], currentIndex: 1, isPlaying: false, elapsed: 6)
        defer { model.shutdownPlayback() }
        model.configureOfflineSongs { $0 == offline.id && offlineAvailable ? offline : nil }
        model.restoreOnlineIdentity(ownerID: "12")
        let entries = model.entryIDs
        let library = PlaylistLibrary(playlists: [.init(id: "local", title: "Local playlist", artwork: .playlist)])
        library.restoreOnlineIdentity(ownerID: "12")
        library.configureOfflineSongs { $0 == offline.id && offlineAvailable ? offline : nil }
        XCTAssertEqual(library.addSongs([downloaded], to: "local"), 1)

        var invalidated = song(downloaded.id)
        invalidated.artwork = .deferred(id: "music:fixture:cover", placeholder: .missing)
        var refreshed = invalidated
        refreshed.artwork = .file(onlineCover)
        refreshed.artworkURL = onlineCover
        refreshed.artworkBackdrop = .init(red: 0.8, green: 0.7, blue: 0.6)
        for replacement in [invalidated, refreshed] {
            model.updateArtwork([downloaded.id: replacement])
            library.updateArtwork(songs: [downloaded.id: replacement])
            XCTAssertEqual(model.queue, [downloaded, downloaded])
            XCTAssertEqual(library.songs(in: "local"), [downloaded])
            XCTAssertEqual(library.displayArtwork(of: try XCTUnwrap(library.playlist("local"))), downloaded.artwork)
        }

        try FileManager.default.removeItem(at: downloadedCover)
        model.updateArtwork([downloaded.id: refreshed])
        library.updateArtwork(songs: [downloaded.id: refreshed])
        let online = downloaded.replacingArtwork(from: refreshed)
        XCTAssertEqual(model.queue, [online, online])
        XCTAssertEqual(library.songs(in: "local"), [online])

        offlineAvailable = false
        model.updateArtwork([downloaded.id: invalidated])
        library.updateArtwork(songs: [downloaded.id: invalidated])
        let awaitingArtwork = downloaded.replacingArtwork(from: invalidated)
        XCTAssertEqual(model.queue, [awaitingArtwork, awaitingArtwork])
        XCTAssertEqual(library.songs(in: "local"), [awaitingArtwork])
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.currentIndex, 1)
        XCTAssertEqual(model.elapsed, 6)
        XCTAssertFalse(model.isPlaying)
    }

    func testOfflineRefreshPreservesMissingLocalSongsUntilCatalogRecoversThem() {
        let missing = song("missing.wav"), present = song("present.wav"), downloaded = song("netease:12:34")
        let model = NowPlayingModel(queue: [missing, present, downloaded, missing], currentIndex: 3, isPlaying: false, elapsed: 9)
        defer { model.shutdownPlayback() }
        let entries = model.entryIDs
        var downloadedAvailable = false
        model.configureOfflineSongs { id in
            id == downloaded.id && downloadedAvailable ? downloaded : nil
        }
        model.reconcileAvailability(songs: [present])
        XCTAssertEqual(model.unavailableIDs, [missing.id, downloaded.id])

        downloadedAvailable = true
        model.reconcileOfflineAvailability()

        XCTAssertEqual(model.unavailableIDs, [missing.id])
        XCTAssertEqual(model.entryIDs, entries)
        XCTAssertEqual(model.currentIndex, 3)
        XCTAssertEqual(model.elapsed, 9)
        XCTAssertEqual(model.queue[2], downloaded)

        model.reconcileAvailability(songs: [missing, present])
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertEqual(model.entryIDs, entries)
    }

    func testRepeatedOfflineRefreshDoesNotReviveRemovedLocalDownloadAlias() {
        let downloaded = song("网易云/Album/song.flac")
        let model = NowPlayingModel(queue: [downloaded], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        var downloadedAvailable = true
        model.configureOfflineSongs { $0 == downloaded.id && downloadedAvailable ? downloaded : nil }
        XCTAssertTrue(model.hasOfflineCurrentSong)

        downloadedAvailable = false
        model.reconcileOfflineAvailability()
        XCTAssertEqual(model.unavailableIDs, [downloaded.id])
        model.reconcileOfflineAvailability()
        XCTAssertEqual(model.unavailableIDs, [downloaded.id])

        downloadedAvailable = true
        model.reconcileOfflineAvailability()
        XCTAssertTrue(model.hasOfflineCurrentSong)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
    }

    func testRemovedOfflineFileReturnsToAccountAvailabilityRules() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = song("netease:12:34")
        let model = NowPlayingModel(queue: [track], currentIndex: 0, isPlaying: false, elapsed: 9)
        defer { model.shutdownPlayback() }
        var available = true
        var resourceCalls = 0
        model.configurePlayback(resolveResource: { _ in
            resourceCalls += 1
            throw URLError(.notConnectedToInternet)
        }, persistenceURL: directory.appendingPathComponent("queue.json"))
        model.configureOfflineSongs { $0 == track.id && available ? track : nil }
        model.restoreOnlineIdentity(ownerID: nil)
        XCTAssertTrue(model.hasOfflineCurrentSong)

        available = false
        model.reconcileOfflineAvailability()
        XCTAssertFalse(model.hasOfflineCurrentSong)
        XCTAssertEqual(model.unavailableIDs, [track.id])
        XCTAssertEqual(model.elapsed, 9)
        model.togglePlayback()
        await model.waitForResourceResolution()
        XCTAssertEqual(resourceCalls, 0)
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.errorMessage, "请登录原账号后重试")

        model.restoreOnlineIdentity(ownerID: "12")
        model.reconcileAvailability(songs: [track])
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertEqual(model.current.title, track.title)
        await model.flushQueuePersistence()
    }

    func testLateOfflineIndexHydratesPendingSnapshotAndPersistsUsableMetadata() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let track = song("netease:12:34")
        let file = directory.appendingPathComponent("queue.json")
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { model.shutdownPlayback() }
        model.configurePlayback(resolveURL: { _ in nil }, persistenceURL: file)
        let saved = NowPlayingModel.SavedQueue(ids: [track.id], index: 0, elapsed: 13,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(track)])
        XCTAssertTrue(model.restoreQueue(songs: [], restoredState: .success(saved)))
        XCTAssertFalse(model.unavailableIDs.isEmpty)
        model.configureOfflineSongs { $0 == track.id ? track : nil }
        XCTAssertTrue(model.hasOfflineCurrentSong)
        XCTAssertEqual(model.current, track)
        XCTAssertTrue(model.unavailableIDs.isEmpty)
        XCTAssertEqual(model.elapsed, 13)
        await model.flushQueuePersistence()
        let persisted = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: file))
        XCTAssertEqual(persisted.songs?.first?.title, track.title)
        XCTAssertNil(persisted.songs?.first?.unavailabilityReason)
        XCTAssertEqual(persisted.elapsed, 13)
    }

    func testRuntimeUsesOfflineFileBeforeOnlineResolverAndResumesPastEstimatedDuration() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioURL = directory.appendingPathComponent("download.wav")
        try PlayerTestFixtures.silentAudio(at: audioURL, seconds: 30)
        let track = song("netease:12:34")
        let store = directory.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let saved = NowPlayingModel.SavedQueue(ids: [track.id], index: 0, elapsed: 17,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(track)])
        try JSONEncoder().encode(saved).write(to: store.appendingPathComponent("playback.json"))
        let model = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let previousSongs = LocalLibrary.songLibrary.songs
        defer {
            model.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previousSongs)
            LocalLibrary.downloads.setLocalSongs(previousSongs)
        }
        let runtime = LocalLibraryRuntime(
            documents: directory,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: PlaylistLibrary(playlists: []),
            player: model,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        var onlineCalls = 0, publications = 0
        runtime.onLibraryPublished = { publications += 1 }
        runtime.configureOnlineResolver { _ in
            onlineCalls += 1
            throw URLError(.userAuthenticationRequired)
        }
        runtime.configureOfflineResolver { id in
            id == track.id ? PlaybackResource(url: audioURL, quality: "lossless") : nil
        }
        model.configureOfflineSongs { $0 == track.id ? track : nil }
        await runtime.restoreCachedState()
        XCTAssertEqual(publications, 1)
        XCTAssertTrue(model.hasOfflineCurrentSong)
        XCTAssertEqual(model.duration, 10)
        XCTAssertEqual(model.elapsed, 17)
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.hasAudioEngine)

        model.togglePlayback()
        await model.waitForResourceResolution()
        for _ in 0..<40 where model.elapsed <= 17.1 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(onlineCalls, 0)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.duration, 30, accuracy: 0.01)
        XCTAssertGreaterThan(model.elapsed, 17.1)
        XCTAssertLessThan(model.elapsed, 21)
        XCTAssertEqual(model.actualQuality, "lossless")
        model.restoreOnlineIdentity(ownerID: nil)
        XCTAssertTrue(model.isPlaying)
        XCTAssertTrue(model.hasOfflineCurrentSong)
        await model.flushQueuePersistence()
    }

    func testOfflineRequestsPreserveSelectionAndOnlyAcknowledgePlayableMusic() {
        let local = song("local.m4a"), downloaded = song("netease:42:1"), remote = song("netease:42:2")
        let model = NowPlayingModel(queue: [local], currentIndex: 0, isPlaying: false)
        model.configureOfflineSongs { $0 == downloaded.id ? downloaded : nil }
        model.appendLater([local])
        var denied = 0
        var feedback: [LibraryHaptics.Feedback] = []
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denied += 1 })) {
            LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                model.requestPlay([remote, local, downloaded], startingAt: 0, from: "Search")
                XCTAssertNil(model.pendingPlay)
                XCTAssertTrue(feedback.isEmpty)
                model.requestPlay([remote, local, downloaded], startingAt: 2, from: "Album")
                XCTAssertEqual(model.pendingPlay?.songs.map(\.id), [local.id, downloaded.id])
                XCTAssertEqual(model.pendingPlay?.startingIndex, 1)
                model.requestPlay([remote, downloaded], from: "Album", shuffled: true)
                XCTAssertEqual(model.pendingPlay?.songs.map(\.id), [downloaded.id])
                XCTAssertEqual(feedback, [.impact, .impact])
                XCTAssertEqual(denied, 1)
            }
        }
    }

    private func song(_ id: String) -> LibrarySongItem {
        LibrarySongItem(id: id, title: "Downloaded song", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, artwork: .favorites, duration: 10)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
