import Observation
import Synchronization
import XCTest
@testable import NeoMusic

@MainActor
final class LocalAlbumIndexTests: XCTestCase {
    func testAlbumIdentityRetainsStoredKeysWhenMetadataChangesAndWhenRestored() {
        var track = LibrarySongItem(id: "track", title: "Track", artist: "Performer", album: "Record",
                                    albumArtist: "Album Artist", trackNumber: 1, artwork: .missing)
        XCTAssertEqual(track.albumID, "Album Artist\u{001F}Record")
        track.albumDirectory = "Discography/Record"
        XCTAssertEqual(track.albumID, "folder:Discography/Record")
        track.onlineAlbumID = 42
        XCTAssertEqual(track.albumID, "catalog:album:42")
        XCTAssertEqual(PlaybackSongSnapshot(track).song.albumID, track.albumID)
    }

    func testColdStartResolvesLegacyAlbumPreferencesAndQueuedSongToSameAlbum() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacyID = "folder:Records/Live"
        defaults.set([legacyID], forKey: AppDefaultsKey.favoriteAlbums)
        defaults.set([legacyID], forKey: AppDefaultsKey.pinnedAlbums)
        let queueURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: queueURL) }
        let legacyQueue = """
        {"ids":["Records/Live/track"],"index":0,"elapsed":12,"repeatMode":"off","shuffled":false,"source":"Live",
         "songs":[{"id":"Records/Live/track","title":"Track","artist":"Artist","album":"Live","albumArtist":"Artist",
            "albumDirectory":"Records/Live","trackNumber":1,"discNumber":1,"duration":90,"addedOrder":0,
            "isFavorite":false,"isPinned":false,"artistReferences":[]}]}
        """
        try Data(legacyQueue.utf8).write(to: queueURL)

        let app = AppContainer(albumDefaults: defaults)
        defer { app.player.shutdownPlayback() }
        app.player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: queueURL)
        XCTAssertTrue(app.player.restoreQueue(songs: []))
        XCTAssertEqual(app.player.sourceTitle, "Live")
        let restored = try XCTUnwrap(app.player.queue.first)
        app.songLibrary.replace([song("Records/Live/track", track: 1, album: "Live", directory: "Records/Live")])
        let detail = try XCTUnwrap(app.albumDetail(restored.albumID))
        XCTAssertEqual(detail.songs.map(\.id), [restored.id])
        XCTAssertTrue(detail.isFavorite)
        XCTAssertTrue(detail.isPinned)
        XCTAssertTrue(app.pinned.contains { $0.id == legacyID })
        XCTAssertEqual(app.playbackCollection(.album(restored.albumID)),
                       PlaybackCollectionReference(kind: .localAlbum, id: legacyID, ownerID: nil, title: "Live"))
    }

    func testRepeatedReadsAndFavoriteChangesReusePreparedAlbumMetadata() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let first = song("first", track: 1)
        let second = song("second", track: 2)
        let library = SongLibrary(songs: [second, first], defaults: defaults)
        let index = library.albumIndex
        for _ in 0..<10 {
            XCTAssertTrue(library.albumIndex === index)
            XCTAssertEqual(library.albumIndex.songIDsByAlbum[first.albumID], [first.id, second.id])
        }
        library.replace([second, first])
        XCTAssertTrue(library.albumIndex === index)
        library.setFavorite(first.id, true)
        XCTAssertTrue(library.albumIndex === index)
        XCTAssertEqual(library.song(id: first.id)?.isFavorite, true)
        var pinned = library.songs
        pinned[0].isPinned = true
        library.replace(pinned)
        XCTAssertTrue(library.albumIndex === index)
        XCTAssertEqual(library.song(id: second.id)?.isPinned, true)
    }

    func testMetadataArtworkOrderingAndRemovalRebuildIndex() throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let first = song("first", track: 1, artist: "First Artist")
        var second = song("second", track: 2, artist: "Second Artist")
        second.addedOrder = 10
        let library = SongLibrary(songs: [second, first], defaults: defaults)
        let initial = library.albumIndex
        XCTAssertEqual(initial.items.first?.subtitle, "First Artist / Second Artist")
        XCTAssertEqual(initial.items.first?.addedOrder, 10)
        XCTAssertEqual(initial.albumIDsByArtist["Second Artist"], [first.albumID])
        var changed = first
        changed.artwork = .file(URL(fileURLWithPath: "/album-index/changed.png"))
        library.replace([second, changed])
        XCTAssertFalse(library.albumIndex === initial)
        XCTAssertEqual(library.albumIndex.items.first?.artwork, changed.artwork)
        var laterDisc = changed
        laterDisc.discNumber = 2
        library.replace([second, laterDisc])
        XCTAssertEqual(library.albumIndex.songIDsByAlbum[first.albumID], [second.id, first.id])
        XCTAssertEqual(library.albumIndex.items.first?.artwork, second.artwork)
        library.replace([song("renamed", track: 1, album: "Renamed")])
        XCTAssertEqual(library.albumIndex.items.first?.title, "Renamed")
        XCTAssertEqual(library.albumIndex.songIDsByAlbum[first.albumID], ["renamed"])
        library.replace([])
        XCTAssertTrue(library.albumIndex.items.isEmpty)
        XCTAssertTrue(library.albumIndex.songIDsByAlbum.isEmpty)
        XCTAssertTrue(library.albumIndex.albumIDsByArtist.isEmpty)
    }

    func testAlbumProjectionKeepsFirstKnownYearAndOrderedDeduplicatedCredits() throws {
        let artists = (0..<24).map { "Artist \($0)" }
        let tracks = (0..<26).map { index in
            var track = song("track-\(index)", track: index + 1, artist: artists[index % artists.count])
            track.addedOrder = index - 32
            if index == 0 { track.artwork = .playlist }
            if index == 3 { track.year = 2026 }
            if index == 7 { track.year = 1985 }
            return track
        }
        let index = LocalAlbumIndex(songs: Array(tracks.reversed()))
        let album = try XCTUnwrap(index.items.first)
        XCTAssertEqual(album.artwork, .playlist)
        XCTAssertEqual(album.addedOrder, -7)
        XCTAssertEqual(album.year, 2026)
        XCTAssertEqual(album.subtitle, artists.joined(separator: " / "))
        XCTAssertEqual(index.songIDsByAlbum[album.id], tracks.map(\.id))
        XCTAssertEqual(index.albumIDsByArtist, Dictionary(uniqueKeysWithValues: artists.map { ($0, [album.id]) }))
    }

    func testPresentationOverlaysAlbumPreferencesAndResolvesCurrentSongState() throws {
        let saved = LocalLibrary.songLibrary.songs
        let track = song("album-index-\(UUID().uuidString)", track: 1, directory: UUID().uuidString)
        let id = track.albumID
        defer {
            LocalLibrary.favoriteAlbums.remove(id)
            LocalLibrary.pinnedAlbums.remove(id)
            LocalLibrary.deletedAlbums.remove(id)
            LocalLibrary.songLibrary.replace(saved)
        }
        LocalLibrary.songLibrary.replace([track])
        let index = LocalLibrary.songLibrary.albumIndex
        LocalLibrary.favoriteAlbums.insert(id)
        LocalLibrary.pinnedAlbums.insert(id)
        let item = try XCTUnwrap(LocalLibrary.albums.first { $0.id == id })
        XCTAssertTrue(item.isFavorite)
        XCTAssertTrue(item.isPinned)
        XCTAssertTrue(LocalLibrary.pinned.contains { $0.id == id })
        var favorite = track
        favorite.isFavorite = true
        LocalLibrary.songLibrary.replace([favorite])
        XCTAssertEqual(LocalLibrary.albumDetail(id)?.songs.first?.isFavorite, true)
        XCTAssertTrue(LocalLibrary.songLibrary.albumIndex === index)
        LocalLibrary.deletedAlbums.insert(id)
        XCTAssertFalse(LocalLibrary.albums.contains { $0.id == id })
        XCTAssertNil(LocalLibrary.albumDetail(id))
        LocalLibrary.deletedAlbums.remove(id)
        XCTAssertEqual(LocalLibrary.albumDetail(id)?.songs.first?.id, track.id)
        XCTAssertTrue(LocalLibrary.songLibrary.albumIndex === index)
    }

    func testExternalPagesDoNotRecomputeRetainedLibraryDetailsOrDownloadAliases() throws {
        let app = AppContainer(albumDefaults: UserDefaults(suiteName: UUID().uuidString)!)
        defer { app.player.shutdownPlayback() }
        let local = song("local-track", track: 1)
        let retained = (1...64).map { song("netease:42:\($0)", track: $0) }
        app.songLibrary.replace([local])
        app.songLibrary.replaceOnline(retained)
        let playlist = try XCTUnwrap(app.playlistLibrary.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        XCTAssertEqual(app.playlistLibrary.addSongs([local], to: playlist.id), 1)

        var retainedAliasReads = 0
        let retainedIDs = Set(retained.map(\.id))
        app.songLibrary.downloadedFileID = { id in
            if retainedIDs.contains(id) { retainedAliasReads += 1 }
            return nil
        }
        app.songLibrary.refreshDownloadPresentation()
        retainedAliasReads = 0
        let albumChanges = Mutex(0), recentChanges = Mutex(0), mergedChanges = Mutex(0)
        for (offset, source) in ["search", "home", "artists"].enumerated() {
            withObservationTracking { _ = app.albumDetail(local.albumID) } onChange: { albumChanges.withLock { $0 += 1 } }
            withObservationTracking { _ = app.recentlyAdded } onChange: { recentChanges.withLock { $0 += 1 } }
            withObservationTracking { _ = app.songLibrary.allSongs } onChange: { mergedChanges.withLock { $0 += 1 } }
            app.songLibrary.replaceExternalSongs([song("netease:42:\(100 + offset)", track: 1)], source: source)
        }
        XCTAssertEqual(albumChanges.withLock { $0 }, 0)
        XCTAssertEqual(recentChanges.withLock { $0 }, 0)
        XCTAssertEqual(mergedChanges.withLock { $0 }, 3)
        XCTAssertEqual(retainedAliasReads, 0)
        XCTAssertEqual(app.songLibrary.allSongs.count, 68)

        var modified = local
        modified.duration = 250
        app.songLibrary.replace([modified])
        XCTAssertGreaterThan(albumChanges.withLock { $0 }, 0)
        XCTAssertGreaterThan(recentChanges.withLock { $0 }, 0)
        XCTAssertEqual(app.albumDetail(local.albumID)?.songs.first?.duration, 250)
    }

    func testLocalFavoriteEditsSkipCatalogAliasResolutionAndPreserveOrder() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracks = (1...32).map { song("local-\($0)", track: $0) }
        let online = (1...64).map { song("netease:42:\($0)", track: $0) }
        let library = SongLibrary(songs: tracks, defaults: defaults)
        var future = online[0]
        future.isFavorite = true
        future.favoriteAddedAt = .distantFuture
        library.replaceOnline([future] + online.dropFirst())
        var aliasReads = 0
        library.downloadedFileID = { _ in aliasReads += 1; return nil }
        library.refreshDownloadPresentation()
        aliasReads = 0
        library.setFavorite(tracks[3].id, true)
        library.setFavorite(tracks[7].id, true)
        XCTAssertEqual(library.favoriteSongs.map(\.id), [future.id, tracks[7].id, tracks[3].id])
        library.setFavorite(tracks[3].id, false)
        XCTAssertEqual(library.favoriteSongs.map(\.id), [future.id, tracks[7].id])
        XCTAssertEqual(aliasReads, 0)
        XCTAssertEqual(library.allSongs.prefix(32).map(\.id), tracks.map(\.id))
        XCTAssertEqual(library.allSongs[7].isFavorite, true)
        XCTAssertEqual(library.visibleSong(id: tracks[3].id)?.isFavorite, false)
    }

    func testIndexedObservationFollowsMissingHiddenAndRestoredOnlineSong() {
        let local = song("Downloads/local", track: 1)
        let remote = song("netease:42:10", track: 1)
        let library = SongLibrary(songs: [local])
        let arrivals = Mutex(0), visibility = Mutex(0)
        withObservationTracking { _ = library.song(id: remote.id) } onChange: { arrivals.withLock { $0 += 1 } }
        library.replaceExternalSongs([song("netease:42:99", track: 1)], source: "search")
        XCTAssertEqual(arrivals.withLock { $0 }, 0)
        library.replaceExternalSongs([remote], source: "home")
        XCTAssertEqual(arrivals.withLock { $0 }, 1)
        XCTAssertEqual(library.visibleSong(id: remote.id), remote)
        withObservationTracking { _ = library.visibleSong(id: remote.id) } onChange: { visibility.withLock { $0 += 1 } }
        library.downloadedFileID = { $0 == remote.id ? local.id : nil }
        library.refreshDownloadPresentation()
        XCTAssertEqual(visibility.withLock { $0 }, 1)
        XCTAssertNil(library.visibleSong(id: remote.id))
        XCTAssertEqual(library.song(id: remote.id), remote)
        withObservationTracking { _ = library.visibleSong(id: remote.id) } onChange: { visibility.withLock { $0 += 1 } }
        library.downloadedFileID = nil
        library.refreshDownloadPresentation()
        XCTAssertEqual(visibility.withLock { $0 }, 2)
        XCTAssertEqual(library.visibleSong(id: remote.id), remote)
        withObservationTracking { _ = library.song(id: remote.id) } onChange: { arrivals.withLock { $0 += 1 } }
        library.replaceExternalSongs([], source: "home")
        XCTAssertEqual(arrivals.withLock { $0 }, 2)
        XCTAssertNil(library.song(id: remote.id))
    }

    func testExternalCoverVisitsOnlyOccurrencesInTheRequestedSource() {
        let library = SongLibrary(songs: [])
        let tracks = (0..<128).map { song("netease:42:\($0)", track: $0) }
        let target = tracks[3]
        let duplicate = song(target.id, track: 3)
        let home = song(target.id, track: 3)
        library.replaceExternalSongs([home], source: "home")
        library.replaceExternalSongs(tracks + [duplicate], source: "search")

        var visits = 0
        library.onExternalArtworkCandidate = { visits += 1 }
        var cover = target
        cover.artwork = .favorites
        library.updateOnlineArtwork([target.id: cover], source: "search")
        XCTAssertEqual(visits, 2)
        XCTAssertEqual(target.artwork, .favorites)
        XCTAssertEqual(duplicate.artwork, .favorites)
        XCTAssertEqual(home.artwork, .missing)

        let replacement = song(target.id, track: 3)
        library.replaceExternalSongs([replacement], source: "search")
        cover.artwork = .playlist
        library.updateOnlineArtwork([target.id: cover], source: "search")
        XCTAssertEqual(visits, 3)
        XCTAssertEqual(replacement.artwork, .playlist)
        XCTAssertEqual(target.artwork, .favorites)
    }

    func testMeasureInitialOnlineCatalogPublication() {
        let tracks = (1...2048).map { song("netease:42:\($0)", track: $0) }
        measureMetrics([.wallClockTime], automaticallyStartMeasuring: false) {
            let library = SongLibrary(songs: [])
            startMeasuring()
            library.replaceOnline(tracks)
            stopMeasuring()
            XCTAssertEqual(library.song(id: tracks.last!.id), tracks.last)
        }
    }

    private func song(_ id: String, track: Int, album: String = "Album", artist: String = "Artist", directory: String = "index") -> LibrarySongItem {
        LibrarySongItem(id: id, title: id, artist: artist, album: album, albumArtist: artist,
                        trackNumber: track, artwork: .missing, albumDirectory: directory)
    }
}
