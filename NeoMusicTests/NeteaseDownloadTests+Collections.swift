import Foundation
import Observation
import Synchronization
import XCTest
@testable import NeoMusic

extension NeteaseDownloadTests {
    @MainActor func testSharedProgressDoesNotConferOwnershipAndOnlyLastPlaylistCanStopAJob() async throws {
        let root = try directory()
        let metadata = #"{"code":200,"songs":[{"id":12,"name":"Shared"},{"id":13,"name":"Single"},{"id":14,"name":"Only A"}]}"#
        let store = store(root, responses: [metadata, metadata, metadata])
        let record = NeteaseDownloadRecord(metadata: song(15), relativePath: "网易云/done.flac",
            lyricsRelativePath: nil, quality: .lossless, downloadedAt: Date(), ownerID: 1)
        let file = store.musicDirectory.appending(path: record.relativePath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("done".utf8).write(to: file)
        try persist(Saved(records: [record]), root: root)
        await store.activate(try saved())
        store.changingNetwork = true
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        let library = app.playlistLibrary
        let a = try XCTUnwrap(library.createPlaylist(named: "A", artwork: .playlist, in: nil)).id
        let b = try XCTUnwrap(library.createPlaylist(named: "B", artwork: .playlist, in: nil)).id
        let songs = (12...15).map { id in
            LibrarySongItem(id: "netease:1:\(id)", title: "Track", artist: "Artist", album: "Album",
                            albumArtist: "Artist", trackNumber: id, artwork: .missing)
        }
        library.addSongs(songs, to: a)
        library.addSongs(songs, to: b)
        await integration.restore()
        try await store.enqueue(songIDs: [13])
        try await store.enqueue(songIDs: [12, 13, 14], localPlaylistID: a)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(a))?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(b))?.isActive, false)
        XCTAssertEqual(app.downloads.state(of: songs[0].id), .queued)

        // B shares per-song row progress, but its header stays inactive because B never requested a download.
        library.savePlaylist(b, title: "B", description: "", showsOnProfile: false, artwork: .playlist,
                             songs: [songs[0]])
        await integration.publishMetadataAsync()
        XCTAssertEqual(store.states[14], .queued)
        XCTAssertNotNil(store.resource(songID: 15))

        try await store.enqueue(songIDs: [12], localPlaylistID: b)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist(b))?.isActive, true)
        library.savePlaylist(a, title: "A", description: "", showsOnProfile: false, artwork: .playlist, songs: [])
        for _ in 0..<40 where store.states[14] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[14])
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.states[13], .queued)
        XCTAssertTrue(store.isSongSelection(13))
        library.removeSong(songs[0].id, from: b)
        for _ in 0..<40 where store.states[12] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[12])
        XCTAssertEqual(store.states[13], .queued)
        library.deletePlaylist(b)
        await store.activate(nil)
        await integration.finishPendingMetadataPublication()
        XCTAssertEqual(try Data(contentsOf: file), Data("done".utf8))
        XCTAssertNotNil(store.resource(songID: 15))
    }

    @MainActor func testCollectionHeaderAndStopRespectOwnershipAcrossAlbumFavoritesOnlineAndLocalPlaylists() async throws {
        let root = try directory()
        let albumReply = #"{"code":200,"album":{"id":10,"name":"Album A","artist":{"id":1,"name":"Artist"},"size":2},"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":21,"name":"OnlyAlbum","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}}]}"#
        let albumSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":21,"name":"OnlyAlbum","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}}]}"#
        let onlineDetailReply = #"{"code":200,"playlist":{"id":88,"name":"Online B","creator":{"userId":1,"nickname":"User"},"specialType":0,"trackCount":2,"trackIds":[{"id":12},{"id":22}]}}"#
        let onlineSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":22,"name":"OnlyOnline","ar":[{"id":1,"name":"Artist"}],"al":{"id":20,"name":"Album B"}}]}"#
        let onlineAlbumBMeta = #"{"code":200,"album":{"id":20,"name":"Album B","artist":{"id":1,"name":"Artist"},"size":1},"songs":[{"id":22,"name":"OnlyOnline","ar":[{"id":1,"name":"Artist"}],"al":{"id":20,"name":"Album B"}}]}"#
        let localSongsMeta = #"{"code":200,"songs":[{"id":12,"name":"Shared","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}},{"id":23,"name":"OnlyLocal","ar":[{"id":1,"name":"Artist"}],"al":{"id":30,"name":"Album C"}}]}"#
        let localAlbumCMeta = #"{"code":200,"album":{"id":30,"name":"Album C","artist":{"id":1,"name":"Artist"},"size":1},"songs":[{"id":23,"name":"OnlyLocal","ar":[{"id":1,"name":"Artist"}],"al":{"id":30,"name":"Album C"}}]}"#
        let store = store(root, responses: [
            albumReply, albumSongsMeta, albumReply,
            onlineDetailReply, onlineSongsMeta, albumReply, onlineAlbumBMeta,
            localSongsMeta, albumReply, localAlbumCMeta
        ])
        await store.restore()
        await store.activate(try saved())
        store.changingNetwork = true // Keep jobs queued so we can inspect live states deterministically.

        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account(downloads: store) { nil }, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let sharedTrack = LibrarySongItem(id: "netease:1:12", title: "Shared", artist: "Artist", album: "Album A",
                                          albumArtist: "Artist", trackNumber: 1, artwork: .missing, isFavorite: true)
        let onlineOnlyTrack = LibrarySongItem(id: "netease:1:22", title: "OnlyOnline", artist: "Artist", album: "Album B",
                                              albumArtist: "Artist", trackNumber: 2, artwork: .missing)
        let localOnlyTrack = LibrarySongItem(id: "netease:1:23", title: "OnlyLocal", artist: "Artist", album: "Album C",
                                             albumArtist: "Artist", trackNumber: 3, artwork: .missing)

        app.songLibrary.replaceOnline([sharedTrack, onlineOnlyTrack, localOnlyTrack])
        let onlineID = "netease-playlist:1:88"
        let onlineItem = LibraryPlaylistItem(id: onlineID, title: "Online B", artwork: .playlist, sourceOwnerID: "1")
        app.playlistLibrary.replaceOnlinePlaylists(items: [onlineItem], songs: [onlineID: [sharedTrack, onlineOnlyTrack]], ownerID: "1")
        let localID = try XCTUnwrap(app.playlistLibrary.createPlaylist(named: "Local C", artwork: .playlist, in: nil)).id
        app.playlistLibrary.addSongs([sharedTrack, localOnlyTrack], to: localID)
        await integration.restore()

        let albumRoute = LibraryRoute.album("catalog:album:10")
        let favoritesRoute = LibraryRoute.playlist("favorites")
        let onlineRoute = LibraryRoute.playlist(onlineID)
        let localRoute = LibraryRoute.playlist(localID)

        // 1. Downloading Album A makes Album A's header active, while Favorites, Online B, and Local C remain inactive!
        try await store.enqueueAlbum(id: 10)
        XCTAssertEqual(app.downloads.state(of: sharedTrack.id), .queued, "Per-song row state stays shared everywhere")
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: favoritesRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, false)
        XCTAssertFalse(app.downloads.isDownloading([sharedTrack]), "Un-indexed collection button fallback must not hijack")

        // 2. Tapping Download on Online B and Local C attaches their ownership to Song 12 and activates their headers.
        try await store.enqueuePlaylist(id: 88)
        try await store.enqueue(songIDs: [12, 23], localPlaylistID: localID)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: favoritesRoute)?.isActive, false)
        XCTAssertEqual(store.states[12], .queued)
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(store.states[22], .queued)
        XCTAssertEqual(store.states[23], .queued)

        // 3. Stopping Online B cancels ONLY Song 22 (unique to B), removes B's un-completed collection snapshot,
        //    and keeps Song 12, Album A, and Local C downloading uninterrupted!
        await store.stopCollection(key: "playlist:88")
        XCTAssertNil(store.states[22], "Track owned solely by Online B must be stopped")
        XCTAssertNil(store.collections["playlist:88"], "Un-downloaded collection snapshot should clear when stopped with 0 files")
        XCTAssertEqual(store.states[12], .queued, "Shared track still owned by Album A & Local C must keep downloading")
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(store.states[23], .queued)
        XCTAssertEqual(app.downloads.collectionState(of: onlineRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, true)

        // 4. Stopping Local C cancels ONLY Song 23 (unique to C) and keeps Song 12 + Album A downloading uninterrupted!
        await store.stopSongSelection(songIDs: [12, 23], localPlaylistID: localID)
        XCTAssertNil(store.states[23], "Track owned solely by Local C must be stopped")
        XCTAssertEqual(store.states[12], .queued, "Shared track still owned by Album A must keep downloading")
        XCTAssertEqual(store.states[21], .queued)
        XCTAssertEqual(app.downloads.collectionState(of: localRoute)?.isActive, false)
        XCTAssertEqual(app.downloads.collectionState(of: albumRoute)?.isActive, true)

        // 5. Stopping an individual song row stops that song directly.
        app.downloads.stop([sharedTrack])
        for _ in 0..<40 where store.states[12] != nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNil(store.states[12])
        XCTAssertEqual(store.states[21], .queued, "Other track in Album A keeps downloading")
        withExtendedLifetime(integration) {}
    }

    @MainActor func testPlaylistDownloadAdoptsInFlightSongWithoutCreatingAnotherJob() async throws {
        let root = try directory(), gate = DownloadProcessingGate()
        var job = try stage(root)
        job.isSongSelection = true
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [
            #"{"code":200}"#,
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":0},"songs":[]}"#
        ]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        await store.activate(try saved())
        await gate.waitUntilStarted()
        do {
            try await store.enqueue(songIDs: [12], localPlaylistID: "list")
            XCTAssertFalse(store.isSongSelection(12))
            let snapshot = try XCTUnwrap(AtomicJSONStore.read(Saved.self, from: root.appending(path: "index.json")))
            XCTAssertEqual(snapshot.jobs.map(\.id), [job.id])
            XCTAssertEqual(snapshot.jobs.first?.isSongSelection, false)
        } catch {
            await gate.open()
            throw error
        }
        await gate.open()
        await store.waitForProcessing()
        XCTAssertEqual(store.states[12], .downloaded)
    }

    @MainActor func testProfileRefreshKeepsDownloadSessionAndProcessing() async throws {
        let root = try directory(), job = try stage(root), gate = DownloadProcessingGate()
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#]) { source, _, _, staging in
            await gate.pause()
            let output = staging.appending(path: "processed.flac")
            try FileManager.default.copyItem(at: source, to: output)
            return output
        }
        let original = try saved()
        await store.restore()
        await store.activate(original)
        await gate.waitUntilStarted()
        let revision = store.sessionRevision
        let refreshed = NeteaseSavedSession(profile: .init(userID: original.profile.userID,
            nickname: "Updated", avatarURL: URL(string: "https://example.com/new-avatar.jpg")),
            credential: original.credential)

        await store.activate(refreshed)
        XCTAssertEqual(store.sessionRevision, revision)
        XCTAssertEqual(store.states[12], .processing)
        await gate.open()
        await store.waitForProcessing()
        XCTAssertEqual(store.states[12], .downloaded)
        XCTAssertNotNil(store.resource(songID: 12))
    }

    @MainActor func testDifferentAccountCancelsRestoredTransferWithoutPublishing() async throws {
        let root = try directory(), job = try stage(root)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root)
        await store.restore(); await store.activate(try saved(2)); await store.waitForProcessing()
        XCTAssertTrue(store.records.isEmpty); XCTAssertNil(store.states[12])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "Transfers/" + job.stagedFilename!).path))
    }
    @MainActor func testTruncatedTransferFailsWithoutPublishingFile() async throws {
        let root = try directory(), job = try stage(root, expectedSize: 999)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root)
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        XCTAssertNil(store.records[12]); XCTAssertNil(store.resource(songID: 12))
        guard case .failed = store.states[12] else { return XCTFail("Missing failure state") }
    }
    @MainActor func testRemovalRetainsCollectionAndUnrelatedLocalFile() async throws {
        let root = try directory(), job = try stage(root)
        let collection = NeteaseDownloadCollection(kind: .playlist, id: 55, ownerID: 1, title: "List", artist: "User", orderedSongIDs: [12])
        try persist(Saved(collections: [collection], jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#])
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        let file = try XCTUnwrap(store.resource(songID: 12))
        let path = try XCTUnwrap(store.records[12]?.relativePath)
        XCTAssertEqual(store.recordedSongID(at: path), 12)
        let unrelated = file.deletingLastPathComponent().appending(path: "imported.mp3")
        try Data("user-owned".utf8).write(to: unrelated)
        try await store.remove(songIDs: [12])
        XCTAssertNil(store.records[12]); XCTAssertNil(store.resource(songID: 12))
        XCTAssertNil(store.recordedSongID(at: path))
        let reopened = self.store(root)
        await reopened.restore()
        XCTAssertNil(reopened.records[12])
        XCTAssertNil(reopened.recordedSongID(at: path))
        XCTAssertEqual(reopened.collections[collection.key], collection)
        XCTAssertEqual(store.collections[collection.key], collection)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
    @MainActor func testRemovingCollectionKeepsDownloadedSongAndStaysRemoved() async throws {
        let root = try directory(), job = try stage(root)
        let collection = NeteaseDownloadCollection(kind: .playlist, id: 55, ownerID: 1, title: "List", artist: "User", orderedSongIDs: [12])
        try persist(Saved(collections: [collection], jobs: [job]), root: root)
        let first = store(root, responses: [#"{"code":200}"#])
        await first.restore(); await first.activate(try saved()); await first.waitForProcessing()
        let file = try XCTUnwrap(first.resource(songID: 12))
        try await first.removeCollection(key: collection.key)
        XCTAssertNil(first.collections[collection.key])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let reopened = store(root)
        await reopened.restore()
        XCTAssertNil(reopened.collections[collection.key])
        XCTAssertNotNil(reopened.resource(songID: 12))
    }
    @MainActor func testExternalDeletionAndReturnUpdateDownloadedAvailability() async throws {
        let root = try directory(), job = try stage(root)
        try persist(Saved(jobs: [job]), root: root)
        let store = store(root, responses: [#"{"code":200}"#])
        await store.restore(); await store.activate(try saved()); await store.waitForProcessing()
        let file = try XCTUnwrap(store.resource(songID: 12))
        let content = try Data(contentsOf: file)
        XCTAssertEqual(store.availableFileIDs, [12])
        try FileManager.default.removeItem(at: file)
        await store.reconcileFiles()
        XCTAssertNotNil(store.records[12]); XCTAssertNil(store.resource(songID: 12)); XCTAssertNil(store.states[12])
        XCTAssertTrue(store.availableFileIDs.isEmpty)
        var publications = 0
        store.onRecordsChanged = { publications += 1 }
        await store.reconcileFiles()
        XCTAssertEqual(publications, 0)

        try content.write(to: file)
        await store.reconcileFiles()
        XCTAssertEqual(store.availableFileIDs, [12])
        XCTAssertEqual(store.states[12], .downloaded)
        XCTAssertEqual(publications, 1)
    }
    @MainActor func testRetainedProvenanceDoesNotSkipDownloadAfterFileRemoval() async throws {
        let root = try directory()
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: "网易云/Album [3]/01 Song [12].flac",
            lyricsRelativePath: nil, quality: .lossless, downloadedAt: Date(), ownerID: 1)
        let original = root.appending(path: "Music/" + record.relativePath)
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fLaC-fixture".utf8).write(to: original)
        try persist(Saved(records: [record]), root: root)
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000,"no":2}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":1},"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#
        ])
        await store.restore(); await store.activate(try saved())
        try FileManager.default.removeItem(at: original)
        XCTAssertEqual(store.availableFileIDs, [12])
        try await store.enqueue(songIDs: [12]); await store.waitForProcessing()
        XCTAssertEqual(store.records[12], record); XCTAssertNil(store.resource(songID: 12))
        guard case .failed = store.states[12] else { return XCTFail("Expected real download attempt") }
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.filter { $0.contains("/download/") }.count }, 3)
    }
    @MainActor func testMissingDownloadPublicationRemovesOnlyRequestedCachePaths() async throws {
        let root = try directory()
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)
        let missing = "网易云/Album [3]/deleted.flac", unrelated = "Imported/not-part-of-this-update.flac"
        let tracks = [missing, unrelated].map {
            LocalTrack(id: $0, title: $0, artist: "", album: "", albumArtist: "", trackNumber: 0,
                       duration: 1, artworkData: nil, addedDate: Date())
        }
        let cache = localStore.appending(path: "tracks.json")
        try JSONEncoder().encode(tracks).write(to: cache)
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: missing, lyricsRelativePath: nil,
            quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record]), root: downloadStore)
        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = account(downloads: store) { nil }
        let app = AppContainer()
        let runtime = LocalLibraryRuntime(documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player,
            pinnedAlbums: app.pinnedAlbums, deletedAlbums: app.deletedAlbums, onLocalSongsApplied: app.downloads.setLocalSongs)
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        await runtime.restoreCachedState()
        XCTAssertEqual(Set(app.songLibrary.localSongs.map(\.id)), [missing, unrelated])
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        integration.scheduleMetadataPublication(removeMissingFiles: true)
        integration.scheduleMetadataPublication(revalidateFiles: true)
        await integration.restore()
        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [unrelated])
        let updated = try await LocalLibraryTrackCache().read(from: localStore.appending(path: "tracks.sqlite"))
        XCTAssertEqual(updated?.map(\.id), [unrelated])
    }

    @MainActor func testStopCollectionCancelsMetadataPlanningBeforeJobsPublish() async throws {
        let root = try directory(), store = store(root)
        await store.restore(); await store.activate(try saved())
        let started = expectation(description: "playlist metadata requested")
        NeteaseReplySequenceProtocol.state.withLock { value in
            value.holdNext = true
            value.onRequest = { started.fulfill() }
        }
        let request = Task { try await store.enqueuePlaylist(id: 55) }
        await fulfillment(of: [started], timeout: 2)
        await store.stopCollection(key: "playlist:55")
        switch await request.result {
        case .success: XCTFail("Cancelled planning completed")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        await store.waitForProcessing()
        XCTAssertTrue(store.states.isEmpty); XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.error)
        XCTAssertNil(store.collections["playlist:55"])
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)
    }

    @MainActor func testStoppingLocalPlaylistCancelsSongSelectionPlanning() async throws {
        let root = try directory(), store = store(root)
        await store.restore()
        await store.activate(try saved())
        let started = expectation(description: "song selection metadata requested")
        NeteaseReplySequenceProtocol.state.withLock {
            $0.holdNext = true
            $0.onRequest = { started.fulfill() }
        }
        let preparation = Task { try await store.enqueue(songIDs: [12, 99, 12], localPlaylistID: "list") }
        await fulfillment(of: [started], timeout: 2)

        await store.stopSongSelection(songIDs: [99, 12], localPlaylistID: "list")

        switch await preparation.result {
        case .success: XCTFail("Cancelled selection published jobs")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        await store.waitForProcessing()
        XCTAssertTrue(store.states.isEmpty)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertNil(store.error)
        XCTAssertEqual(NeteaseReplySequenceProtocol.state.withLock { $0.paths.count }, 1)
    }
    @MainActor func testConcurrentSameSongRequestsSharePlanningAndTransferAttempt() async throws {
        let root = try directory()
        let store = store(root, responses: [
            #"{"code":200,"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"album":{"id":3,"name":"Album","size":1},"songs":[{"id":12,"name":"Song","ar":[{"name":"Artist"}],"al":{"id":3,"name":"Album"},"dt":60000}]}"#,
            #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#, #"{"code":200,"data":null}"#
        ])
        await store.restore(); await store.activate(try saved())
        async let first: Void = store.enqueue(songIDs: [12, 12])
        async let second: Void = store.enqueue(songIDs: [12])
        _ = try await (first, second)
        await store.waitForProcessing()
        let paths = NeteaseReplySequenceProtocol.state.withLock { $0.paths }
        XCTAssertEqual(paths.filter { $0.contains("/v3/song/detail") }.count, 1)
        XCTAssertEqual(paths.filter { $0.contains("/download/") }.count, 3)
        XCTAssertEqual(store.states.count, 1)
    }
    @MainActor func testGuestSongMenusUseAnExistingDownloadAndRejectItsRemovedFile() async throws {
        let root = try directory()
        let path = "网易云/Album [3]/Song [12].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(), relativePath: path, lyricsRelativePath: nil,
                                          quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record]), root: root)
        let store = store(root)
        await store.restore()
        let account = account(downloads: store) { nil }
        let app = AppContainer()
        let downloads = DownloadMusicIntegration(account: account, container: app)
        var bridge = OnlineBridge()
        downloads.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        defer { withExtendedLifetime(downloads) {} }
        let home = HomeMusicIntegration(account: account, container: app)
        let artist = ArtistMusicIntegration(account: account, container: app)
        let search = SearchMusicIntegration(account: account, container: app)
        let rows = [(home.songActions(forPlaylist: "home:playlist:1"), "home-guest:12"),
                    (artist.songActions(.artist("catalog:artist:1")), "catalog-guest:12"),
                    (search.songActions, "netease:search-guest:12")]
        var offlineNotices = 0
        var feedback: [LibraryHaptics.Feedback] = []
        func invoke(offline: Bool) {
            LibraryNetworkAccess.$override.withValue(.init(isOffline: { offline }, reportOffline: { offlineNotices += 1 })) {
                LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                    for (actions, id) in rows {
                        let row = LibrarySongItem(id: id, title: "Song", artist: "Artist", album: "Album",
                                                  albumArtist: "Artist", trackNumber: 1, artwork: .missing)
                        actions.playNext(row)
                        actions.playLater(row)
                    }
                }
            }
        }
        invoke(offline: true)
        XCTAssertEqual(app.player.queue.map(\.id), Array(repeating: path, count: 6))
        XCTAssertEqual(feedback, Array(repeating: .impact, count: 6))
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(store.availableFileIDs.contains(12))
        invoke(offline: true)
        XCTAssertEqual(offlineNotices, 6)
        XCTAssertFalse(home.showsLogin || artist.showsLogin || search.showsLogin)
        invoke(offline: false)
        XCTAssertTrue(home.showsLogin && artist.showsLogin && search.showsLogin)
        XCTAssertEqual(app.player.queue.count, 6)
        XCTAssertEqual(feedback.count, 6)

        let otherPath = "网易云/Other [55].flac"
        let cachedRow = LibrarySongItem(id: otherPath, title: "Other", artist: "Artist", album: "Album",
                                        albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        app.songLibrary.replace([cachedRow])
        XCTAssertNil(store.records[55])
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            for (actions, _) in rows { actions.playNext(cachedRow) }
            guard case .error = app.toasts.current?.toast else { return XCTFail("Missing file must report an error") }
        }
        XCTAssertEqual(app.player.queue.count, 6)
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { offlineNotices += 1 })) {
            for (actions, _) in rows { actions.playLater(cachedRow) }
        }
        XCTAssertEqual(offlineNotices, 9)
        XCTAssertEqual(app.player.queue.count, 6)

        try Data([2]).write(to: root.appending(path: "Music/" + otherPath))
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { XCTFail() })) {
            for (actions, _) in rows { actions.playLater(cachedRow) }
        }
        XCTAssertEqual(app.player.queue.suffix(3).map(\.id), Array(repeating: otherPath, count: 3))
    }

    @MainActor func testRealDownloadedUnsubscribedAlbumIsNotInLibraryAndOnlineAlbumPinUpdatesDetailsLive() async throws {
        let root = try directory()
        let path = "网易云/Track [12].flac"
        let file = root.appending(path: "Music/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let record = NeteaseDownloadRecord(metadata: song(12), relativePath: path, lyricsRelativePath: nil,
                                          quality: .lossless, downloadedAt: Date(), ownerID: 1)
        try persist(Saved(records: [record]), root: root)
        let downloadStore = store(root)
        await downloadStore.restore()

        let suite = "AlbumPinLive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppContainer(albumDefaults: defaults)

        let artistSession = NeteaseCapturedHandlerProtocol.session { request in
            switch request.url?.path ?? "" {
            case "/eapi/album/sublist":
                return #"{"code":200,"hasMore":false,"data":[{"id":10,"name":"Album A","artists":[{"id":1,"name":"Artist"}],"size":1,"subTime":1700000000000}]}"#
            case "/eapi/artist/sublist":
                return #"{"code":200,"hasMore":false,"data":[]}"#
            case "/eapi/v1/album/10":
                return #"{"code":200,"album":{"id":10,"name":"Album A","artist":{"id":1,"name":"Artist"},"size":1},"songs":[{"id":12,"name":"Song","ar":[{"id":1,"name":"Artist"}],"al":{"id":10,"name":"Album A"}}]}"#
            case "/eapi/v1/artist/1":
                return #"{"code":200,"artist":{"id":1,"name":"Artist"},"hotSongs":[]}"#
            case "/eapi/artist/albums/1":
                return #"{"code":200,"more":false,"hotAlbums":[{"id":10,"name":"Album A","artist":{"id":1,"name":"Artist"},"size":1,"type":"专辑"}]}"#
            case "/eapi/artist/introduction":
                return #"{"code":200,"briefDesc":"","introduction":[]}"#
            case "/eapi/discovery/simiArtist":
                return #"{"code":200,"artists":[]}"#
            default:
                return #"{"code":200}"#
            }
        }
        defer { artistSession.invalidateAndCancel() }
        let artistClient = NeteaseMusicClient(
            transport: NeteaseAccountClient(session: artistSession, deviceID: "FIXEDDEVICE12345678901234567890123456")
        )
        let artistStore = NeteaseArtistStore(client: artistClient, directory: root.appending(path: "Artists"))
        await artistStore.activate(try saved(), refresh: false)
        let savedSession = try saved()
        let acct = NeteaseAccount(
            readSession: { savedSession },
            saveSession: { _ in },
            deleteSession: {},
            validateCredential: { _ in savedSession.profile },
            cachedAvatar: { _ in nil },
            loadAvatar: { _ in Data() },
            clearAvatarCache: {},
            artists: artistStore,
            downloads: downloadStore
        )
        await acct.restore()

        let downloads = DownloadMusicIntegration(account: acct, container: app)
        var bridge = OnlineBridge()
        downloads.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        defer { withExtendedLifetime(downloads) {} }
        await downloads.restore()

        let local = LibrarySongItem(id: path, title: "Track", artist: "Artist", album: "Album",
                                    albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        app.songLibrary.replace([local])
        app.downloads.setLocalSongs([local])
        await downloads.publishMetadataAsync()
        XCTAssertNotNil(app.downloadedAlbumDetail("catalog:album:3"))

        // Before subscribing to album 3 (the downloaded record's albumID), the real downloaded album projection must have isInLibrary == false.
        let downloaded = try XCTUnwrap(app.downloadedAlbumItems.first { $0.id == "catalog:album:3" })
        XCTAssertFalse(downloaded.isInLibrary, "Real downloaded unsubscribed album must not expose library membership")

        // Now connect ArtistMusicIntegration, load subscribed album + detail + artist detail, and toggle pin live.
        let artistIntegration = ArtistMusicIntegration(account: acct, container: app)
        artistIntegration.connect()
        await artistStore.activate(savedSession, refresh: true)
        await artistStore.refresh(force: true)
        await artistIntegration.load(.album("catalog:album:10"))
        await artistIntegration.load(.artist("catalog:artist:1"))

        XCTAssertEqual(artistIntegration.albumDetail(10)?.isInLibrary, true)
        XCTAssertEqual(artistIntegration.albumDetail(10)?.isPinned, false)
        XCTAssertEqual(artistIntegration.artistDetail(1)?.albums.first(where: { $0.id == "catalog:album:10" })?.isPinned, false)
        XCTAssertEqual(app.albums.first(where: { $0.id == "catalog:album:10" })?.isPinned, false)

        app.menuActions.togglePin(.album("catalog:album:10"))
        XCTAssertEqual(artistIntegration.albumDetail(10)?.isPinned, true, "Album detail must reflect pin immediately")
        XCTAssertEqual(artistIntegration.artistDetail(1)?.albums.first(where: { $0.id == "catalog:album:10" })?.isPinned, true,
                       "Artist detail album card must reflect pin immediately")
        XCTAssertEqual(app.albums.first(where: { $0.id == "catalog:album:10" })?.isPinned, true)

        app.menuActions.togglePin(.album("catalog:album:10"))
        XCTAssertEqual(artistIntegration.albumDetail(10)?.isPinned, false, "Album detail must reflect unpin immediately")
        XCTAssertEqual(artistIntegration.artistDetail(1)?.albums.first(where: { $0.id == "catalog:album:10" })?.isPinned, false,
                       "Artist detail album card must reflect unpin immediately")
    }
}
