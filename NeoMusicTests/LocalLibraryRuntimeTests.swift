import AVFoundation
import Observation
import Synchronization
import XCTest
import UIKit
@testable import NeoMusic

@MainActor
final class LocalLibraryAlbumProjectionTests: XCTestCase {
    func testDerivedArtworkReclamationKeepsExactSnapshotReferencesAndUnreadableStores() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let tracks = root.appending(path: "tracks.sqlite")
        let directory = LocalLibraryTrackCache.artworkDirectory(for: tracks)
        let queue = root.appending(path: "playback.json")
        let playlists = root.appending(path: "playlists.json")
        let online = root.appending(path: "online-playlist-preferences-2.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var files: [URL] = []
        for byte in UInt8(1)...UInt8(7) {
            let key = try LocalMusicScanner.storeArtwork(Data([byte]), in: directory)
            files.append(directory.appending(path: key + ".image"))
        }
        let track = LocalTrack(id: "track.flac", title: "Track", artist: "Artist", album: "Album",
            albumArtist: "Artist", trackNumber: 1, duration: 60, artworkData: nil, addedDate: Date(),
            artworkKey: files[0].deletingPathExtension().lastPathComponent)
        var previousTrack = track
        previousTrack.artworkKey = files[5].deletingPathExtension().lastPathComponent
        let link = directory.appending(path: String(repeating: "a", count: 64) + ".image")
        let outside = root.appending(path: "outside.image")
        try Data([42]).write(to: outside)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let cache = LocalLibraryTrackCache()
        try await cache.write([track], to: tracks)
        func song(_ file: URL) -> PlaybackSongSnapshot {
            PlaybackSongSnapshot(LibrarySongItem(id: "netease:2:3", title: "Song", artist: "", album: "", albumArtist: "",
                trackNumber: 1, artwork: .file(file)))
        }
        try AtomicJSONStore.write(NowPlayingModel.SavedQueue(ids: ["netease:2:3"], index: 0, elapsed: 0,
            repeatMode: .off, shuffled: false, songs: [song(files[1])]), to: queue)
        try AtomicJSONStore.write(PlaylistLibrary.Snapshot(playlists: [], folders: [], placement: [:],
            nextOrder: 0, onlineSongs: ["netease:2:3": song(files[2])]), to: playlists)
        try Data("invalid online preferences".utf8).write(to: online)
        try await cache.reclaimOrphanedArtwork(at: tracks, previousTracks: [previousTrack], retaining: [files[4]])
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let preference = PlaylistLibrary.OnlinePreference(favorite: false, pinned: false, folder: nil, firstSeen: nil,
            lastPlayed: nil, retained: .init(title: "Cover", subtitle: nil, artworkFile: files[3], songIDs: []))
        try AtomicJSONStore.write(["netease-playlist:2:1": preference], to: online)
        try await cache.reclaimOrphanedArtwork(at: tracks, previousTracks: [previousTrack], retaining: [files[4]])
        XCTAssertTrue(files.dropLast().allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[6].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: outside), Data([42]))
    }

    func testAlbumShelfPreservesOrderArtworkCreditsAndVisibility() throws {
        let prefix = UUID().uuidString
        func song(_ name: String, folder: String, artist: String, disc: Int = 1,
                  track: Int, artwork: Artwork = .missing, added: Int) -> LibrarySongItem {
            LibrarySongItem(id: "\(prefix)/\(name)", title: name, artist: artist, album: name,
                            albumArtist: artist, trackNumber: track, artwork: artwork,
                            albumDirectory: "\(prefix)/\(folder)", discNumber: disc, addedOrder: added)
        }
        var first = song("First", folder: "a", artist: "B", track: 1, artwork: .favorites, added: 10)
        first.artworkData = Data([1, 2, 3])
        first.artworkBackdrop = AlbumArtworkBackdrop(red: 0.1, green: 0.2, blue: 0.3)
        let second = song("Second", folder: "a", artist: "A", track: 2, added: 90)
        let repeatedArtist = song("Disc 2", folder: "a", artist: "B", disc: 2, track: 1, added: 20)
        let last = song("Other album", folder: "z", artist: "C", track: 1, added: 30)
        let hidden = song("Hidden", folder: "m", artist: "D", track: 1, added: 100)
        let previous = LocalLibrary.songLibrary.songs
        defer {
            LocalLibrary.songLibrary.replace(previous)
            LocalLibrary.favoriteAlbums.remove(first.albumID)
            LocalLibrary.pinnedAlbums.remove(first.albumID)
            LocalLibrary.deletedAlbums.remove(hidden.albumID)
        }
        LocalLibrary.favoriteAlbums.insert(first.albumID)
        LocalLibrary.pinnedAlbums.insert(first.albumID)
        LocalLibrary.deletedAlbums.insert(hidden.albumID)
        LocalLibrary.songLibrary.replace([last, repeatedArtist, hidden, second, first])

        let albums = LocalLibrary.albums
        XCTAssertEqual(albums.map(\.id), [first.albumID, last.albumID])
        let album = try XCTUnwrap(albums.first)
        XCTAssertEqual(album.title, "First")
        XCTAssertEqual(album.subtitle, "B / A")
        XCTAssertEqual(album.addedOrder, 90)
        XCTAssertTrue(album.isFavorite)
        XCTAssertTrue(album.isPinned)
        XCTAssertEqual(album.albumBackdrop, first.artworkBackdrop)
        if case .favorites = album.artwork {} else { XCTFail("The first track's artwork must remain the album cover") }
        let detail = try XCTUnwrap(LocalLibrary.albumDetail(first.albumID))
        XCTAssertEqual(detail.title, album.title)
        XCTAssertEqual(detail.subtitle, album.subtitle)
        XCTAssertEqual(detail.songs.first?.artworkData, first.artworkData)
        XCTAssertEqual(detail.albumBackdrop, first.artworkBackdrop)
        XCTAssertTrue(detail.isFavorite)
        XCTAssertTrue(detail.isPinned)
        if case .favorites = detail.artwork {} else { XCTFail("Album detail must share the shelf cover") }
        XCTAssertEqual(detail.songs.map(\.id), [first.id, second.id, repeatedArtist.id])
        XCTAssertNil(LocalLibrary.albumDetail(hidden.albumID))
        XCTAssertNil(LocalLibrary.albumDetail("missing-\(prefix)"))

        LocalLibrary.deletedAlbums.remove(hidden.albumID)
        XCTAssertEqual(LocalLibrary.albums.map(\.id), [first.albumID, hidden.albumID, last.albumID])
    }

    func testLocalArtistsAreNotSynthesizedAndOnlineSongsSkipFolderAlbumIndex() throws {
        let prefix = UUID().uuidString
        let artist = "\(prefix)-Artist"
        let local = LibrarySongItem(id: "\(prefix)/local.wav", title: "Local", artist: artist, album: "Local Album",
                                    albumArtist: artist, trackNumber: 1, artwork: .missing,
                                    albumDirectory: "\(prefix)/local")
        let downloadedNetease = LibrarySongItem(id: "\(prefix)/netease.flac", title: "Netease", artist: artist,
                                                album: "Online Album", albumArtist: artist, trackNumber: 1,
                                                artwork: .missing, albumDirectory: "\(prefix)/netease", onlineAlbumID: 999)
        let previous = LocalLibrary.songLibrary.songs
        defer { LocalLibrary.songLibrary.replace(previous) }
        LocalLibrary.songLibrary.replace([local, downloadedNetease])

        XCTAssertFalse(LocalLibrary.artists.contains { $0.id == artist })
        XCTAssertTrue(LocalLibrary.albums.contains { $0.id == local.albumID })
        XCTAssertFalse(LocalLibrary.albums.contains { $0.id == "folder:\(prefix)/netease" })
        XCTAssertEqual(downloadedNetease.albumID, "catalog:album:999")
    }
}

@MainActor
final class LocalLibraryRuntimeTests: XCTestCase {
    func testColdPlaylistsAndQueueUseFirstVisibleLocalDuplicateAndPreserveOccurrences() async throws {
        for hidesAlbum in [false, true] {
            let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: documents) }
            let store = documents.appending(path: "state")
            let suite = "QueueRestoration.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            func track(_ id: String, _ title: String, folder: String) -> LocalTrack {
                LocalTrack(id: id, title: title, artist: "Artist", album: folder, albumArtist: "Artist",
                           trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast,
                           albumDirectory: folder)
            }

            let duplicate = "duplicate.flac"
            let hidden = "hidden.flac"
            try AtomicJSONStore.write([
                track(duplicate, "First", folder: "Hidden"),
                track(duplicate, "Second", folder: "Visible"),
                track(duplicate, "Third", folder: "Another"),
                track(hidden, "Hidden track", folder: "Hidden")
            ], to: store.appending(path: "tracks.json"))

            let online = LibrarySongItem(id: "netease:42:10", title: "Online metadata", artist: "", album: "",
                                         albumArtist: "", trackNumber: 1, artwork: .missing)
            let snapshot = LibrarySongItem(id: "snapshot.flac", title: "Saved metadata", artist: "", album: "",
                                           albumArtist: "", trackNumber: 1, artwork: .missing)
            let missing = "missing.flac"
            let queueIDs = [duplicate, duplicate, hidden, online.id, snapshot.id, missing]
            let entryIDs = queueIDs.map { _ in UUID() }
            let queue = NowPlayingModel.SavedQueue(ids: queueIDs, index: 1, elapsed: 23, repeatMode: .one,
                shuffled: false, source: nil, entryIDs: entryIDs, songs: [PlaybackSongSnapshot(snapshot)])
            try AtomicJSONStore.write(queue, to: store.appending(path: "playback.json"))

            let savedPlaylist = PlaylistLibrary.SavedPlaylist(id: "saved", title: "Saved", description: "",
                showsOnProfile: false, isFavorite: false, isPinned: false, isSystem: false,
                addedOrder: 0, lastPlayedOrder: 0, updatedOrder: 0, artworkData: nil, songs: [duplicate, hidden, missing])
            try AtomicJSONStore.write(PlaylistLibrary.Snapshot(playlists: [savedPlaylist], folders: [],
                placement: [:], nextOrder: 0), to: store.appending(path: "playlists.json"))

            let songs = SongLibrary(songs: [], defaults: defaults)
            songs.replaceOnline([online])
            let playlistLibrary = PlaylistLibrary(playlists: [])
            let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
            defer { player.shutdownPlayback() }
            player.restoreOnlineIdentity(ownerID: "42")
            let runtime = LocalLibraryRuntime(documents: documents, store: store, songLibrary: songs,
                playlistLibrary: playlistLibrary, player: player,
                favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
                deletedAlbums: LibrarySelectionSet(ids: hidesAlbum ? ["folder:Hidden"] : []),
                defaults: defaults, onLocalSongsApplied: { _ in })
            await runtime.restoreCachedState()

            XCTAssertTrue(runtime.hasRestoredPlayback)
            XCTAssertEqual(player.queue.map(\.id), queueIDs)
            XCTAssertEqual(player.entryIDs, entryIDs)
            XCTAssertEqual(player.currentIndex, 1)
            XCTAssertEqual(player.elapsed, 23)
            XCTAssertEqual(player.repeatMode, .one)
            XCTAssertFalse(player.isPlaying)
            let expectedTitle = hidesAlbum ? "Second" : "First"
            let playlistSongs = playlistLibrary.songs(in: savedPlaylist.id)
            XCTAssertEqual(playlistSongs.map(\.id), savedPlaylist.songs)
            XCTAssertEqual(playlistSongs.first?.title, expectedTitle)
            XCTAssertEqual(playlistSongs.filter { $0.unavailabilityReason != nil }.map(\.id),
                           hidesAlbum ? [hidden, missing] : [missing])
            XCTAssertEqual(player.queue.prefix(2).map(\.title), [expectedTitle, expectedTitle])
            XCTAssertEqual(player.queue.first { $0.id == snapshot.id }?.title, snapshot.title)
            var unavailable: Set<String> = [online.id, missing]
            if hidesAlbum { unavailable.insert(hidden) }
            XCTAssertEqual(player.unavailableIDs, unavailable)
        }
    }

    func testImportAndScanReconcileVisibleQueueMatchesWithoutMovingOccurrences() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let store = documents.appending(path: "state")
        let suite = "QueueScan.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        try FileManager.default.createDirectory(at: root.appending(path: "Visible"), withIntermediateDirectories: true)
        let duplicate = "Visible/repeated.wav"
        let broken = "broken.wav"
        try writeWave(root.appending(path: duplicate))
        try Data("invalid audio".utf8).write(to: root.appending(path: broken))

        func track(_ id: String, title: String, folder: String) -> LocalTrack {
            LocalTrack(id: id, title: title, artist: "Artist", album: folder, albumArtist: "Artist",
                       trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast,
                       albumDirectory: folder)
        }
        try AtomicJSONStore.write([
            track(duplicate, title: "First", folder: "Hidden"),
            track(duplicate, title: "Second", folder: "Visible"),
            track(duplicate, title: "Third", folder: "Other"),
            track(broken, title: "Cached broken", folder: "")
        ], to: store.appending(path: "tracks.json"))
        let queueIDs = [duplicate, broken, duplicate]
        let entryIDs = queueIDs.map { _ in UUID() }
        let queue = NowPlayingModel.SavedQueue(ids: queueIDs, index: 0, elapsed: 0, repeatMode: .off,
                                              shuffled: false, entryIDs: entryIDs)
        try AtomicJSONStore.write(queue, to: store.appending(path: "playback.json"))

        let deletedAlbums = LibrarySelectionSet(ids: [])
        let songs = SongLibrary(songs: [], defaults: defaults)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: store, songLibrary: songs,
            playlistLibrary: PlaylistLibrary(playlists: []), player: player, favoriteAlbums: LibrarySelectionSet(ids: []),
            pinnedAlbums: LibrarySelectionSet(ids: []), deletedAlbums: deletedAlbums, defaults: defaults,
            onLocalSongsApplied: { _ in })
        await runtime.restoreCachedState()
        XCTAssertEqual(player.queue.map(\.title), ["First", "Cached broken", "First"])
        XCTAssertTrue(player.unavailableIDs.isEmpty)

        deletedAlbums.insert("folder:Hidden")
        await runtime.importFile(broken)
        XCTAssertEqual(player.queue.map(\.title), ["Second", "Cached broken", "Second"])
        XCTAssertEqual(player.queue.map(\.id), queueIDs)
        XCTAssertEqual(player.entryIDs, entryIDs)
        XCTAssertEqual(player.unavailableIDs, [broken])

        player.reconcileAvailability(songForID: runtime.visibleSong(id:))
        XCTAssertEqual(player.queue.map(\.title), ["Second", "Cached broken", "Second"])
        XCTAssertEqual(player.entryIDs, entryIDs)
        XCTAssertEqual(player.unavailableIDs, [broken], "Publishing the online or downloaded catalog must respect local scan failures")

        await runtime.refresh()
        XCTAssertEqual(player.queue.map(\.title), ["repeated", "Cached broken", "repeated"])
        XCTAssertEqual(player.queue.map(\.id), queueIDs)
        XCTAssertEqual(player.entryIDs, entryIDs)
        XCTAssertEqual(player.unavailableIDs, [broken])

        runtime.completeInitialPlaybackRestoration(ownerID: nil, songs: runtime.allSongs)
        XCTAssertTrue(runtime.isInitialPlaybackReady)
        XCTAssertEqual(player.entryIDs, entryIDs)
        XCTAssertEqual(player.unavailableIDs, [broken], "Completing startup after a scan must respect local scan failures")
    }

    func testAcknowledgedScanStatusDoesNotAskAgainOnRescan() async throws {
        let documents = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let music = AppStoragePaths.musicDirectory(in: documents)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: music.appendingPathComponent("old.ogg"))
        let suite = "scan-status-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: documents.appendingPathComponent("state"),
            songLibrary: SongLibrary(songs: [], defaults: defaults), playlistLibrary: PlaylistLibrary(playlists: []),
            player: player, favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults, onLocalSongsApplied: { _ in })

        await runtime.refresh()
        XCTAssertEqual(runtime.pendingStatus, "跳过 1 个不支持的音频文件。")
        runtime.acknowledgeStatus()
        await runtime.refresh()
        XCTAssertNil(runtime.pendingStatus)

        try Data("x".utf8).write(to: music.appendingPathComponent("another.ogg"))
        await runtime.refresh()
        XCTAssertEqual(runtime.pendingStatus, "跳过 2 个不支持的音频文件。")
    }

    func testColdRestoreUsesPersistedPaletteAndRefreshUpdatesIt() async throws {
        let documents = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let store = documents.appendingPathComponent("state")
        let metadataURL = store.appendingPathComponent("tracks.json")
        let artworkDirectory = metadataURL.appendingPathExtension("startup")
        try FileManager.default.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }.pngData())
        let old = AlbumArtworkBackdrop(red: 1, green: 1, blue: 1)
        let colorURL = documents.appendingPathComponent("Caches/ArtworkBackdrops.json")
        _ = try await AlbumArtworkBackdropPreparer(cacheURL: colorURL) { _ in old }.prepare(["cached": data])
        var snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: colorURL)) as? [String: Any])
        let colors = try XCTUnwrap(snapshot["colors"] as? [String: Any])
        let key = try XCTUnwrap(colors.keys.first)
        snapshot["version"] = 1
        let stalePalette = try JSONSerialization.data(withJSONObject: snapshot)
        try stalePalette.write(to: colorURL)
        let legacyURL = store.appendingPathComponent("artwork-backdrops.json")
        try stalePalette.write(to: legacyURL)
        let artworkURL = artworkDirectory.appendingPathComponent(key + ".image")
        try data.write(to: artworkURL)
        let track = LocalTrack(id: "cached.wav", title: "Cached", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast, artworkKey: key, artworkBackdrop: old)
        try JSONEncoder().encode([track]).write(to: metadataURL)
        let suite = "WarmArtwork.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let songs = SongLibrary(songs: [], defaults: defaults)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        var publications: [[LibrarySongItem]] = []
        let runtime = LocalLibraryRuntime(documents: documents, store: store,
            songLibrary: songs, playlistLibrary: PlaylistLibrary(playlists: []), player: player,
            favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults,
            backdropPreparer: AlbumArtworkBackdropPreparer(cacheURL: colorURL),
            onLocalSongsApplied: { publications.append($0) })
        await runtime.restoreCachedState()
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertEqual(publications.count, 1)
        let published = try XCTUnwrap(publications.first?.first)
        XCTAssertEqual(published.artworkBackdrop, old)
        XCTAssertEqual(try Data(contentsOf: colorURL), stalePalette)
        XCTAssertEqual(published.artworkURL, artworkURL)
        XCTAssertEqual(try Data(contentsOf: artworkURL), data)

        try Data("invalid audio".utf8).write(to: runtime.root.appendingPathComponent(track.id))
        await runtime.refresh()
        let color = try XCTUnwrap(songs.songs.first?.artworkBackdrop)
        XCTAssertEqual(color.colorScheme, .dark)
        XCTAssertEqual(color.red, 0, accuracy: 0.01)
        XCTAssertEqual(songs.albumIndex.items.first?.albumBackdrop, color)
        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: colorURL)) as? [String: Any])
        XCTAssertEqual(persisted["version"] as? Int, AlbumArtworkBackdropPreparer.cacheVersion)
        XCTAssertEqual(try Data(contentsOf: legacyURL), stalePalette)
    }

    func testIndependentRuntimesPublishOnlyToTheirInjectedLibraries() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstDocuments = root.appendingPathComponent("first")
        let secondDocuments = root.appendingPathComponent("second")
        let firstStore = firstDocuments.appendingPathComponent("state")
        let secondStore = secondDocuments.appendingPathComponent("state")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: firstStore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondStore, withIntermediateDirectories: true)
        let firstTrack = LocalTrack(id: "first.wav", title: "First", artist: "Artist", album: "First album",
            albumArtist: "Artist", trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast)
        let secondTrack = LocalTrack(id: "second.wav", title: "Second", artist: "Artist", album: "Second album",
            albumArtist: "Artist", trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast)
        try JSONEncoder().encode([firstTrack]).write(to: firstStore.appendingPathComponent("tracks.json"))
        try JSONEncoder().encode([secondTrack]).write(to: secondStore.appendingPathComponent("tracks.json"))
        let suite = "IndependentRuntimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstSongs = SongLibrary(songs: [], defaults: defaults)
        let secondSongs = SongLibrary(songs: [], defaults: defaults)
        let firstPlayer = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let secondPlayer = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { firstPlayer.shutdownPlayback(); secondPlayer.shutdownPlayback() }
        var firstPublications: [[String]] = [], secondPublications: [[String]] = []
        let first = LocalLibraryRuntime(documents: firstDocuments, store: firstStore,
            songLibrary: firstSongs, playlistLibrary: PlaylistLibrary(playlists: []), player: firstPlayer,
            favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults,
            onLocalSongsApplied: { firstPublications.append($0.map(\.id)) })
        let second = LocalLibraryRuntime(documents: secondDocuments, store: secondStore,
            songLibrary: secondSongs, playlistLibrary: PlaylistLibrary(playlists: []), player: secondPlayer,
            favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults,
            onLocalSongsApplied: { secondPublications.append($0.map(\.id)) })
        let appSongs = LocalLibrary.songLibrary.songs
        await first.restoreCachedState()
        XCTAssertEqual(firstSongs.songs.map(\.id), [firstTrack.id])
        XCTAssertTrue(secondSongs.songs.isEmpty)
        XCTAssertEqual(firstPublications, [[firstTrack.id]])
        XCTAssertTrue(secondPublications.isEmpty)
        await second.restoreCachedState()
        XCTAssertEqual(first.localSongs.map(\.id), [firstTrack.id])
        XCTAssertEqual(second.localSongs.map(\.id), [secondTrack.id])
        XCTAssertEqual(firstPublications, [[firstTrack.id]])
        XCTAssertEqual(secondPublications, [[secondTrack.id]])
        XCTAssertEqual(LocalLibrary.songLibrary.songs, appSongs)
    }

    func testCachedMetadataOutsideSupportedRangeDoesNotPreventLibraryRestore() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let store = documents.appending(path: "state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cacheURL = store.appending(path: "tracks.json")
        let validDate = Date(timeIntervalSince1970: 1_800_000_000.75)
        let tracks = [
            LocalTrack(id: "duration.wav", title: "Oversized duration", artist: "Artist", album: "Album",
                albumArtist: "Artist", trackNumber: 1, duration: 1e30, artworkData: nil, addedDate: validDate),
            LocalTrack(id: "date.wav", title: "Oversized date", artist: "Artist", album: "Album",
                albumArtist: "Artist", trackNumber: 2, duration: 1_200.75, artworkData: nil,
                addedDate: Date(timeIntervalSince1970: -1e30)),
            LocalTrack(id: "total.wav", title: "Overflowing total", artist: "Artist", album: "Album",
                albumArtist: "Artist", trackNumber: 3, duration: Double(Int.max).nextDown, artworkData: nil,
                addedDate: validDate),
        ]
        let snapshot = try JSONEncoder().encode(tracks)
        try snapshot.write(to: cacheURL)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: store,
            songLibrary: SongLibrary(songs: []), playlistLibrary: PlaylistLibrary(playlists: []), player: player,
            favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), onLocalSongsApplied: { _ in })

        await runtime.restoreCachedState()

        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertEqual(Set(runtime.localSongs.map(\.id)), Set(tracks.map(\.id)))
        let duration = try XCTUnwrap(runtime.visibleSong(id: tracks[0].id))
        XCTAssertEqual(duration.duration, 0)
        XCTAssertEqual(duration.addedOrder, 1_800_000_000)
        let date = try XCTUnwrap(runtime.visibleSong(id: tracks[1].id))
        XCTAssertEqual(date.duration, 1_200)
        XCTAssertEqual(date.addedOrder, 0)
        let largeDuration = try XCTUnwrap(runtime.visibleSong(id: tracks[2].id)).duration
        guard largeDuration == 0 else { return XCTFail("Unbounded duration would overflow the playlist total") }
        XCTAssertEqual(TrackFilterProjection.fastPath(.init(tracks: runtime.localSongs, query: ""))?.totalDuration, 1_200)
        XCTAssertEqual(try Data(contentsOf: cacheURL), snapshot)
    }

    func testUnreadablePlaybackDoesNotBlockScansOrOverwriteAndCanRestoreOnRetry() async throws {
        let documents = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let url = store.appendingPathComponent("playback.json")
        let unreadable = Data("incomplete snapshot".utf8)
        try unreadable.write(to: url)
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: PlaylistLibrary(playlists: []),
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        await runtime.restoreCachedState()
        XCTAssertFalse(runtime.hasRestoredPlayback)
        XCTAssertTrue(runtime.isInitialLibraryReady)
        runtime.completeInitialPlaybackRestoration(ownerID: "42", songs: [])
        XCTAssertFalse(runtime.isInitialPlaybackReady)
        player.saveQueueForBackground()
        await player.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), unreadable)

        try writeWave(runtime.root.appendingPathComponent("initial.wav"))
        await runtime.refresh()
        XCTAssertEqual(runtime.localSongs.map(\.id), ["initial.wav"])
        try writeWave(runtime.root.appendingPathComponent("imported.wav"))
        await runtime.importFile("imported.wav")
        XCTAssertEqual(Set(runtime.localSongs.map(\.id)), ["initial.wav", "imported.wav"])
        try FileManager.default.removeItem(at: runtime.root.appendingPathComponent("initial.wav"))
        await runtime.refresh()
        XCTAssertEqual(runtime.localSongs.map(\.id), ["imported.wav"])
        XCTAssertFalse(runtime.hasRestoredPlayback)
        player.saveQueueForBackground()
        await player.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), unreadable)

        let song = LibrarySongItem(id: "netease:42:9", title: "Saved song", artist: "Artist",
            album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        let saved = NowPlayingModel.SavedQueue(ids: [song.id], index: 0, elapsed: 28,
            repeatMode: .off, shuffled: false, songs: [PlaybackSongSnapshot(song)])
        try JSONEncoder().encode(saved).write(to: url)
        await runtime.refresh()
        XCTAssertTrue(runtime.hasRestoredPlayback)
        runtime.completeInitialPlaybackRestoration(ownerID: "42", songs: [])
        XCTAssertTrue(runtime.isInitialPlaybackReady)
        XCTAssertEqual(player.current.title, song.title)
        XCTAssertEqual(player.elapsed, 28)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasAudioEngine)
        await player.flushQueuePersistence()
    }

    func testCancelledImportHandsOffQueuedPaths() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let store = documents.appending(path: "state")
        let cacheURL = store.appending(path: "tracks.json")
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let suite = "ImportHandoff.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstID = "first.wav"
        let queuedID = "queued.wav"
        let expectedIDs: Set<String> = [firstID, queuedID]
        try writeWave(root.appending(path: firstID))
        try writeWave(root.appending(path: queuedID))
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        try XCTUnwrap(cover.pngData()).write(to: root.appending(path: "cover.png"))

        let extracting = expectation(description: "First import reached the artwork extractor")
        let published = expectation(description: "Follow-up import published both paths")
        let release = DispatchSemaphore(value: 0)
        let pauseOnce = Mutex(true)
        let preparer = AlbumArtworkBackdropPreparer { _ in
            if pauseOnce.withLock({ pending in
                defer { pending = false }
                return pending
            }) {
                extracting.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            return nil
        }
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: store,
            songLibrary: SongLibrary(songs: [], defaults: defaults), playlistLibrary: PlaylistLibrary(playlists: []),
            player: player, favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults, backdropPreparer: preparer,
            onLocalSongsApplied: { songs in
                if Set(songs.map(\.id)) == expectedIDs {
                    XCTAssertFalse(Task.isCancelled)
                    published.fulfill()
                }
            })
        await runtime.restoreCachedState()

        // Keep the synchronous extraction gate off the cooperative executor.
        let scannerExecutor = DispatchQueue(label: "LocalLibraryRuntimeTests.import")
        let first = Task(executorPreference: scannerExecutor) { await runtime.importFile(firstID) }
        guard await XCTWaiter.fulfillment(of: [extracting], timeout: 5) == .completed else {
            first.cancel()
            release.signal()
            await first.value
            return XCTFail("Initial import did not reach the extraction gate")
        }
        XCTAssertTrue(runtime.isScanning)
        XCTAssertTrue(runtime.localSongs.isEmpty)
        let sqliteURL = store.appending(path: "tracks.sqlite")
        let beforeImport = try await LocalLibraryTrackCache().read(from: sqliteURL)
        XCTAssertNil(beforeImport)
        await runtime.importFile(queuedID)
        first.cancel()
        release.signal()
        await first.value

        await fulfillment(of: [published], timeout: 5)
        XCTAssertEqual(Set(runtime.localSongs.map(\.id)), expectedIDs)
        let savedAfterImport = try await LocalLibraryTrackCache().read(from: sqliteURL)
        let tracks = try XCTUnwrap(savedAfterImport)
        XCTAssertEqual(Set(tracks.map(\.id)), expectedIDs)
    }

    func testCancelledMissingFileBatchRetriesWithoutDiscardingUnrelatedPlaylistTracks() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: documents) }
        let store = documents.appending(path: "state", directoryHint: .isDirectory)
        let tracksURL = store.appending(path: "tracks.sqlite")
        let playlistsURL = store.appending(path: "playlists.json")
        let suite = "MissingFileBatchTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func makeRuntime(_ playlists: PlaylistLibrary, _ player: NowPlayingModel) -> LocalLibraryRuntime {
            LocalLibraryRuntime(documents: documents, store: store,
                songLibrary: SongLibrary(songs: [], defaults: defaults), playlistLibrary: playlists, player: player,
                favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
                deletedAlbums: LibrarySelectionSet(ids: []), defaults: defaults, onLocalSongsApplied: { _ in })
        }

        let playlists = PlaylistLibrary(playlists: [])
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = makeRuntime(playlists, player)
        await runtime.restoreCachedState()
        let originalIDs = ["still-present.wav", "missing.wav", "outside-batch.wav"]
        for id in originalIDs { try writeWave(runtime.root.appending(path: id)) }
        await runtime.refresh()
        let playlist = try XCTUnwrap(playlists.createPlaylist(named: "Local mix", artwork: .playlist, in: nil))
        let originalSongs = try originalIDs.map { try XCTUnwrap(runtime.visibleSong(id: $0)) }
        playlists.addSongs(originalSongs, to: playlist.id)
        await playlists.flushPersistence()
        let savedTracks = try Data(contentsOf: tracksURL)
        let savedPlaylists = try Data(contentsOf: playlistsURL)

        // An unrelated missing file is outside the scope of this targeted refresh.
        for id in ["missing.wav", "outside-batch.wav"] {
            try FileManager.default.removeItem(at: runtime.root.appending(path: id))
        }
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await runtime.removeMissingFiles(["missing.wav"])
        }.value
        await playlists.flushPersistence()
        XCTAssertEqual(Set(runtime.localSongs.map(\.id)), Set(originalIDs))
        XCTAssertEqual(playlists.songs(in: playlist.id).map(\.id), originalIDs)
        XCTAssertEqual(try Data(contentsOf: tracksURL), savedTracks)
        XCTAssertEqual(try Data(contentsOf: playlistsURL), savedPlaylists)

        // A stale missing-file notification must keep a file that exists at scan time.
        await runtime.removeMissingFiles(["still-present.wav"])
        await playlists.flushPersistence()
        let retainedIDs = ["still-present.wav", "outside-batch.wav"]
        XCTAssertEqual(Set(runtime.localSongs.map(\.id)), Set(retainedIDs))
        XCTAssertEqual(playlists.songs(in: playlist.id).map(\.id), retainedIDs)

        let restoredPlaylists = PlaylistLibrary(playlists: [])
        let restoredPlayer = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { restoredPlayer.shutdownPlayback() }
        let restored = makeRuntime(restoredPlaylists, restoredPlayer)
        await restored.restoreCachedState()
        XCTAssertEqual(Set(restored.localSongs.map(\.id)), Set(retainedIDs))
        XCTAssertEqual(restoredPlaylists.songs(in: playlist.id).map(\.id), retainedIDs)
        XCTAssertNil(restoredPlaylists.persistenceError)
    }

    func testUnreadablePlaylistsRetryAfterPlaybackRestoresAndPreservePublishedOnlineCollection() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let suite = "PlaylistRestore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        try writeWave(root.appending(path: "local.wav"))
        let store = documents.appending(path: "state")
        let url = store.appending(path: "playlists.json")
        let broken = Data("invalid playlists".utf8)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try broken.write(to: url)
        let playlists = PlaylistLibrary(playlists: [])
        let songLibrary = SongLibrary(songs: [], defaults: defaults)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: store, songLibrary: songLibrary,
            playlistLibrary: playlists, player: player, favoriteAlbums: LibrarySelectionSet(ids: []),
            pinnedAlbums: LibrarySelectionSet(ids: []), deletedAlbums: LibrarySelectionSet(ids: []),
            defaults: defaults, onLocalSongsApplied: { _ in })
        await runtime.restoreCachedState()
        XCTAssertTrue(runtime.hasRestoredPlayback)
        XCTAssertNotNil(playlists.persistenceError)
        XCTAssertNil(playlists.createPlaylist(named: "Unavailable", artwork: .playlist, in: nil))
        await runtime.refresh()
        let track = try XCTUnwrap(runtime.localSongs.first)
        XCTAssertEqual(track.id, "local.wav")
        XCTAssertEqual(try Data(contentsOf: url), broken)

        let repaired = PlaylistLibrary(playlists: [])
        let otherURL = store.appending(path: "repair.json")
        XCTAssertTrue(repaired.configurePersistence(url: otherURL, songs: [track]))
        let folder = repaired.createFolder(named: "Recovered folder", in: nil)
        let local = try XCTUnwrap(repaired.createPlaylist(named: "Recovered", artwork: .playlist, in: folder.id))
        XCTAssertEqual(repaired.addSongs([track], to: local.id), 1)
        await repaired.flushPersistence()
        let online = LibraryPlaylistItem(id: "online", title: "Online", artwork: .playlist, sourceOwnerID: "42")
        let preferences = store.appending(path: "online-playlist-preferences-42.json")
        try AtomicJSONStore.write([online.id: PlaylistLibrary.OnlinePreference(favorite: false, pinned: false,
            folder: folder.id, firstSeen: .distantPast, lastPlayed: nil)], to: preferences)
        let savedPreferences = try Data(contentsOf: preferences)
        playlists.replaceOnlinePlaylists(items: [online], songs: [online.id: [track]], ownerID: "42")
        await playlists.flushPersistence()
        XCTAssertNotNil(playlists.persistenceError)
        XCTAssertEqual(try Data(contentsOf: preferences), savedPreferences)

        try Data(contentsOf: otherURL).write(to: url, options: .atomic)
        await runtime.refresh()
        XCTAssertTrue(runtime.hasRestoredPlayback)
        XCTAssertNil(playlists.persistenceError)
        XCTAssertEqual(playlists.playlist(local.id)?.title, "Recovered")
        XCTAssertEqual(playlists.folderID(of: online.id), folder.id)
        XCTAssertEqual(playlists.songs(in: local.id).map(\.id), [track.id])
        XCTAssertEqual(playlists.songs(in: online.id).map(\.id), [track.id])
        XCTAssertNotNil(playlists.createPlaylist(named: "New after repair", artwork: .playlist, in: nil))
        await playlists.flushPersistence()
    }

    func testLocalPlaybackRemainsUsableAfterUnreadableQueueAndRetryKeepsChosenSong() async throws {
        let documents = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        try writeWave(root.appendingPathComponent("chosen.wav"))
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let url = store.appendingPathComponent("playback.json")
        let broken = Data("unreadable queue".utf8)
        try broken.write(to: url)
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: PlaylistLibrary(playlists: []),
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        await runtime.restoreCachedState()
        player.saveQueueForBackground()
        await player.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), broken)
        XCTAssertFalse(runtime.hasRestoredPlayback)

        let chosen = LibrarySongItem(id: "chosen.wav", title: "Chosen song", artist: "Artist",
            album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
        player.repeatMode = .off
        player.play([chosen], from: "Local album", shuffled: false)
        XCTAssertTrue(player.hasAudioEngine)
        XCTAssertNil(player.errorMessage)
        XCTAssertEqual(player.current.id, chosen.id)
        await player.flushQueuePersistence()
        let selected = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: url))
        XCTAssertEqual(selected.ids, [chosen.id])
        let occurrence = player.entryIDs
        await runtime.refresh()
        XCTAssertTrue(runtime.hasRestoredPlayback)
        XCTAssertEqual(player.current.id, chosen.id)
        XCTAssertEqual(player.entryIDs, occurrence)
        await player.flushQueuePersistence()
    }

    func testCachedStateRestoresBeforeScanAndPresentationIsReleasedExplicitly() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        try writeWave(root.appendingPathComponent("new.wav"))
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cached = LocalTrack(id: "cached.wav", title: "Cached", artist: "A", album: "B", albumArtist: "A",
                                trackNumber: 1, duration: 1, artworkData: nil, addedDate: .distantPast)
        try JSONEncoder().encode([cached]).write(to: store.appendingPathComponent("tracks.json"))
        let saved = NowPlayingModel.SavedQueue(ids: [cached.id], index: 0, elapsed: 0, repeatMode: .off, shuffled: false)
        try JSONEncoder().encode(saved).write(to: store.appendingPathComponent("playback.json"))
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: PlaylistLibrary(playlists: []),
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        await runtime.restoreCachedState()
        XCTAssertEqual(LocalLibrary.songs.map(\.id), [cached.id])
        XCTAssertEqual(player.queue.map(\.title), [cached.title])
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertFalse(runtime.isInitialPresentationReady)
        XCTAssertFalse(player.hasAudioEngine)
        runtime.completeInitialPresentation()
        XCTAssertTrue(runtime.isInitialPresentationReady)
        XCTAssertFalse(runtime.isInitialPlaybackReady)
        runtime.completeInitialPlaybackRestoration(ownerID: nil, songs: LocalLibrary.songs)
        XCTAssertTrue(runtime.isInitialPlaybackReady)
        await runtime.refresh()
        XCTAssertEqual(LocalLibrary.songs.map(\.id), ["new.wav"])
        XCTAssertTrue(runtime.isInitialPresentationReady)
    }

    func testLibraryPresentationDoesNotWaitForOnlineQueueMetadata() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let song = LibrarySongItem(id: "netease:42:9", title: "Cached recommendation", artist: "Artist",
                                  album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        let original = PlaylistLibrary(playlists: [])
        original.configurePersistence(url: store.appendingPathComponent("playlists.json"), songs: [song])
        let playlistID = try XCTUnwrap(original.createPlaylist(named: "Saved", artwork: .playlist, in: nil)).id
        await original.flushPersistence()
        XCTAssertEqual(original.addSongs([song], to: playlistID), 1)
        await original.flushPersistence()
        let saved = NowPlayingModel.SavedQueue(ids: [song.id], index: 0, elapsed: 4, repeatMode: .all, shuffled: false)
        try JSONEncoder().encode(saved).write(to: store.appendingPathComponent("playback.json"))
        let restored = PlaylistLibrary(playlists: [])
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: restored,
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })

        await runtime.restoreCachedState()
        XCTAssertEqual(player.unavailableIDs, [song.id])
        XCTAssertNotEqual(player.current.title, song.title)
        XCTAssertNotEqual(restored.songs(in: playlistID).first?.title, song.title)
        XCTAssertFalse(runtime.isInitialPresentationReady)

        runtime.completeInitialPresentation()
        XCTAssertTrue(runtime.isInitialPresentationReady)
        XCTAssertFalse(runtime.isInitialPlaybackReady)

        let titlesAtReady = Mutex<[String]?>(nil)
        _ = withObservationTracking { runtime.isInitialPlaybackReady } onChange: {
            MainActor.assumeIsolated {
                titlesAtReady.withLock {
                    $0 = [player.current.title] + restored.songs(in: playlistID).map(\.title)
                }
            }
        }
        runtime.completeInitialPlaybackRestoration(ownerID: "42", songs: [song])

        XCTAssertEqual(titlesAtReady.withLock { $0 }, [song.title, song.title])
        XCTAssertTrue(runtime.isInitialPresentationReady)
        XCTAssertTrue(runtime.isInitialPlaybackReady)
        XCTAssertTrue(player.unavailableIDs.isEmpty)
        XCTAssertEqual(player.elapsed, 4)
        XCTAssertEqual(player.repeatMode, .all)
        XCTAssertFalse(player.hasAudioEngine)
    }

    private func writeWave(_ url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
        buffer.frameLength = 4410
        for index in 0..<4410 { buffer.floatChannelData![0][index] = 0 }
        try file.write(from: buffer)
    }

    func testIncompleteCacheRestoresSavedReferencesBeforeScan() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try writeWave(root.appendingPathComponent("song.wav"))
        let stale = LocalTrack(id: "removed.wav", title: "Removed", artist: "A", album: "B", albumArtist: "A",
                               trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast)
        let cacheURL = store.appendingPathComponent("tracks.json")
        try JSONEncoder().encode([stale]).write(to: cacheURL)
        let song = LibrarySongItem(id: "song.wav", title: "Song", artist: "A", album: "B", albumArtist: "A",
                                   trackNumber: 1, artwork: .missing)
        let original = PlaylistLibrary(playlists: [])
        original.configurePersistence(url: store.appendingPathComponent("playlists.json"), songs: [song])
        let playlistID = try XCTUnwrap(original.createPlaylist(named: "Saved", artwork: .playlist, in: nil)).id
        await original.flushPersistence()
        _ = original.addSongs([song], to: playlistID)
        await original.flushPersistence()
        let queue = NowPlayingModel.SavedQueue(ids: [song.id], index: 0, elapsed: 0, repeatMode: .off, shuffled: false)
        try JSONEncoder().encode(queue).write(to: store.appendingPathComponent("playback.json"))
        let restored = PlaylistLibrary(playlists: [])
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: restored,
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })

        let snapshotAtReady = Mutex<[[String]]?>(nil)
        _ = withObservationTracking { runtime.isInitialLibraryReady } onChange: {
            MainActor.assumeIsolated {
                let snapshot = [LocalLibrary.songs.map(\.id), restored.songs(in: playlistID).map(\.id), player.queue.map(\.id)]
                snapshotAtReady.withLock { $0 = snapshot }
            }
        }
        await runtime.refresh()
        XCTAssertEqual(snapshotAtReady.withLock { $0 }, [[stale.id], [song.id], [song.id]])
        XCTAssertEqual(LocalLibrary.songs.map(\.id), [song.id])
        XCTAssertEqual(restored.songs(in: playlistID).map(\.id), [song.id])
        XCTAssertTrue(runtime.isInitialLibraryReady)
    }

    func testCompleteCacheReleasesShelfBeforeScanAndRetainsStoresOnFailure() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try writeWave(root.appendingPathComponent("song.wav"))
        let cached = LocalTrack(id: "song.wav", title: "Cached title", artist: "A", album: "B", albumArtist: "A",
                               trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast)
        let cacheURL = store.appendingPathComponent("tracks.json")
        let cacheData = try JSONEncoder().encode([cached])
        try cacheData.write(to: cacheURL)
        let song = LibrarySongItem(id: cached.id, title: cached.title, artist: "A", album: "B", albumArtist: "A",
                                   trackNumber: 1, artwork: .missing)
        let playlistURL = store.appendingPathComponent("playlists.json")
        let playbackURL = store.appendingPathComponent("playback.json")
        let original = PlaylistLibrary(playlists: [])
        original.configurePersistence(url: playlistURL, songs: [song])
        let id = try XCTUnwrap(original.createPlaylist(named: "Saved", artwork: .playlist, in: nil)).id
        await original.flushPersistence()
        original.addSongs([song], to: id)
        await original.flushPersistence()
        let playlistData = try Data(contentsOf: playlistURL)
        let playbackData = try JSONEncoder().encode(NowPlayingModel.SavedQueue(
            ids: [song.id], index: 0, elapsed: 0, repeatMode: .off, shuffled: false))
        try playbackData.write(to: playbackURL)
        let restored = PlaylistLibrary(playlists: [])
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: restored,
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        let snapshot = Mutex<[[String]]?>(nil)
        _ = withObservationTracking { runtime.isInitialLibraryReady } onChange: {
            MainActor.assumeIsolated {
                snapshot.withLock { $0 = [LocalLibrary.songs.map(\.title), restored.songs(in: id).map(\.id), player.queue.map(\.id)] }
                try? FileManager.default.removeItem(at: root)
            }
        }
        await runtime.refresh()
        XCTAssertEqual(snapshot.withLock { $0 }, [[cached.title], [song.id], [song.id]])
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertNotNil(runtime.status)
        XCTAssertEqual(LocalLibrary.songs.map(\.title), [cached.title])
        XCTAssertEqual(try Data(contentsOf: cacheURL), cacheData)
        XCTAssertEqual(try Data(contentsOf: playlistURL), playlistData)
        await player.flushQueuePersistence()
        let savedQueue = try JSONDecoder().decode(NowPlayingModel.SavedQueue.self, from: Data(contentsOf: playbackURL))
        XCTAssertEqual(savedQueue.ids, [song.id])
        XCTAssertEqual(savedQueue.index, 0)
        XCTAssertEqual(savedQueue.elapsed, 0)
        XCTAssertEqual(savedQueue.repeatMode, .off)
        XCTAssertFalse(savedQueue.shuffled)
        XCTAssertEqual(player.queue.map(\.id), [song.id])
    }

    func testCancellationAfterCacheRestoreKeepsReadyShelfAndRetriesScan() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer {
            player.shutdownPlayback()
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cached = LocalTrack(id: "removed.wav", title: "Cached", artist: "A", album: "B", albumArtist: "A",
                               trackNumber: 1, duration: 1, artworkData: nil, addedDate: .distantPast)
        let cacheURL = store.appendingPathComponent("tracks.json")
        let cacheData = try JSONEncoder().encode([cached])
        try cacheData.write(to: cacheURL)
        try writeWave(root.appendingPathComponent("new.wav"))
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: PlaylistLibrary(playlists: []),
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        _ = withObservationTracking { runtime.isInitialLibraryReady } onChange: {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        await Task { await runtime.refresh() }.value
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertEqual(LocalLibrary.songs.map(\.id), [cached.id])
        XCTAssertEqual(try Data(contentsOf: cacheURL), cacheData)
        await runtime.refresh()
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertEqual(LocalLibrary.songs.map(\.id), ["new.wav"])
    }

    func testCancelledScanHandsOffQueuedRefresh() async throws {
        let documents = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appending(path: "state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cacheURL = store.appending(path: "tracks.json")
        let cached = LocalTrack(id: "removed.wav", title: "Cached", artist: "A", album: "B", albumArtist: "A",
                               trackNumber: 1, duration: 1, artworkData: nil, addedDate: .distantPast)
        let cacheData = try JSONEncoder().encode([cached])
        try cacheData.write(to: cacheURL)
        try writeWave(root.appending(path: "new.wav"))
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        try XCTUnwrap(cover.pngData()).write(to: root.appending(path: "cover.png"))

        let extracting = expectation(description: "First scan reached the artwork extractor")
        let published = expectation(description: "Queued scan published the new track")
        let release = DispatchSemaphore(value: 0)
        let pauseOnce = Mutex(true)
        let preparer = AlbumArtworkBackdropPreparer { _ in
            if pauseOnce.withLock({ pending in
                defer { pending = false }
                return pending
            }) {
                extracting.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
            return nil
        }
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback() }
        let runtime = LocalLibraryRuntime(documents: documents, store: store,
            songLibrary: SongLibrary(songs: []), playlistLibrary: PlaylistLibrary(playlists: []), player: player,
            favoriteAlbums: LibrarySelectionSet(ids: []), pinnedAlbums: LibrarySelectionSet(ids: []),
            deletedAlbums: LibrarySelectionSet(ids: []), backdropPreparer: preparer, onLocalSongsApplied: { songs in
                if songs.map(\.id) == ["new.wav"] {
                    XCTAssertFalse(Task.isCancelled)
                    published.fulfill()
                }
            })
        // Keep the test's synchronous extraction gate off the cooperative executor.
        let scannerExecutor = DispatchQueue(label: "LocalLibraryRuntimeTests.scan")
        let first = Task(executorPreference: scannerExecutor) { await runtime.refresh() }
        guard await XCTWaiter.fulfillment(of: [extracting], timeout: 5) == .completed else {
            first.cancel()
            release.signal()
            await first.value
            return XCTFail("The initial scan did not reach the extraction gate")
        }
        XCTAssertTrue(runtime.isScanning)
        XCTAssertEqual(runtime.localSongs.map(\.id), [cached.id])
        XCTAssertEqual(try Data(contentsOf: cacheURL), cacheData)
        await runtime.refresh()

        let ready = expectation(description: "Initial presentation waits for the follow-up scan")
        let presentation = Task {
            await runtime.refreshForInitialPresentation()
            XCTAssertFalse(runtime.isScanning)
            XCTAssertEqual(runtime.localSongs.map(\.id), ["new.wav"])
            ready.fulfill()
        }
        let waiterStarted = expectation(description: "The second presentation request starts while scanning")
        let waiterCancelled = expectation(description: "Cancellation releases that request before the scan completes")
        let cancelledPresentation = Task {
            waiterStarted.fulfill()
            await runtime.refreshForInitialPresentation()
            XCTAssertTrue(Task.isCancelled)
            XCTAssertTrue(runtime.isScanning)
            waiterCancelled.fulfill()
        }
        defer { presentation.cancel(); cancelledPresentation.cancel() }
        await fulfillment(of: [waiterStarted], timeout: 5)
        cancelledPresentation.cancel()
        await fulfillment(of: [waiterCancelled], timeout: 5)

        first.cancel()
        release.signal()
        await first.value

        await fulfillment(of: [published, ready], timeout: 5)
        XCTAssertEqual(runtime.localSongs.map(\.id), ["new.wav"])
        let persisted = try await LocalLibraryTrackCache().read(from: store.appending(path: "tracks.sqlite"))
        XCTAssertEqual(persisted?.map(\.id), ["new.wav"])
    }

    func testIncompleteQueueRestoresReferencesWithoutPreparingAudioOrRewritingState() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        defer { player.shutdownPlayback(); try? FileManager.default.removeItem(at: url) }
        let saved = try JSONEncoder().encode(NowPlayingModel.SavedQueue(
            ids: ["new.wav"], index: 0, elapsed: 2, repeatMode: .all, shuffled: false))
        try saved.write(to: url)
        player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: url)
        XCTAssertTrue(player.restoreQueue(songs: []))
        XCTAssertEqual(player.queue.map(\.id), ["new.wav"])
        XCTAssertEqual(player.unavailableIDs, ["new.wav"])
        XCTAssertNil(player.errorMessage, "Missing cached metadata is resolved by the scan before reporting a missing file")
        XCTAssertFalse(player.hasAudioEngine)
        await player.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), saved)
        let song = LibrarySongItem(id: "new.wav", title: "New", artist: "A", album: "B", albumArtist: "A",
                                   trackNumber: 1, artwork: .missing)
        player.reconcileAvailability(songs: [song])
        XCTAssertEqual(player.current.title, "New")
        XCTAssertTrue(player.unavailableIDs.isEmpty)
        XCTAssertFalse(player.hasAudioEngine)
        XCTAssertEqual(player.queue.map(\.id), [song.id])
        XCTAssertEqual(player.repeatMode, .all)
        await player.flushQueuePersistence()
        XCTAssertEqual(try Data(contentsOf: url), saved)
    }

    func testUnchangedTrackCacheDoesNotRewriteAndChangedCachePersists() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("tracks.sqlite")
        let track = LocalTrack(id: "song.wav", title: "Song", artist: "A", album: "B", albumArtist: "A",
                              trackNumber: 1, duration: 1, artworkData: nil, addedDate: .distantPast)
        let cache = LocalLibraryTrackCache()
        _ = try await cache.write([track], to: url)
        let sentinel = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: sentinel], ofItemAtPath: url.path)
        _ = try await cache.read(from: url)
        try await cache.write([track], to: url)
        XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, sentinel)
        try await cache.write([], to: url)
        let cleared = try await LocalLibraryTrackCache().read(from: url)
        XCTAssertEqual(cleared, [])
    }

    func testCancelledInitialRestoreDoesNotPublishCacheOrReady() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let previous = LocalLibrary.songLibrary.songs
        defer {
            LocalLibrary.songLibrary.replace(previous)
            try? FileManager.default.removeItem(at: documents)
        }
        _ = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let cached = LocalTrack(id: "cached.wav", title: "Cached", artist: "A", album: "B", albumArtist: "A",
                               trackNumber: 1, duration: 10, artworkData: nil, addedDate: .distantPast)
        let cacheURL = store.appendingPathComponent("tracks.json")
        let cacheData = try JSONEncoder().encode([cached])
        try cacheData.write(to: cacheURL)
        let restored = PlaylistLibrary(playlists: [])
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: restored,
            player: player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await runtime.refresh()
        }
        await cancelled.value
        XCTAssertFalse(runtime.isInitialLibraryReady)
        XCTAssertNil(runtime.status)
        XCTAssertEqual(LocalLibrary.songLibrary.songs.map(\.id), previous.map(\.id))
        XCTAssertTrue(restored.playlists.isEmpty)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertEqual(try Data(contentsOf: cacheURL), cacheData)
    }

    func testFolderIdentityAndDiscTrackNaturalOrder() {
        func song(_ id: String, artist: String, folder: String, disc: Int, track: Int) -> LibrarySongItem {
            LibrarySongItem(id: id, title: id, artist: artist, album: "同名目录", albumArtist: artist,
                            trackNumber: track, artwork: .missing, albumDirectory: folder, discNumber: disc)
        }
        let a = song("one/10.wav", artist: "A", folder: "one", disc: 1, track: 0)
        let b = song("one/2.wav", artist: "B", folder: "one", disc: 1, track: 0)
        let c = song("two/1.wav", artist: "A", folder: "two", disc: 1, track: 1)
        let d = song("one/disc2.wav", artist: "A", folder: "one", disc: 2, track: 1)
        XCTAssertEqual(a.albumID, b.albumID)
        XCTAssertNotEqual(a.albumID, c.albumID)
        XCTAssertEqual([d, a, b].sorted(by: LibrarySongItem.albumOrder).map(\.id), [b.id, a.id, d.id])
        let previous = LocalLibrary.songLibrary.songs
        defer { LocalLibrary.songLibrary.replace(previous) }
        LocalLibrary.songLibrary.replace([a, b, c])
        XCTAssertEqual(LocalLibrary.albums.count, 2)
        XCTAssertEqual(LocalLibrary.albumDetail(a.albumID)?.songs.count, 2)
    }

    func testFailedDecodeRetainsCachedIdentityAndCancelledRefreshDoesNotWrite() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: documents); LocalLibrary.songLibrary.replace([]) }
        let root = try LocalMusicScanner.prepareDirectory(documents: documents)
        let store = documents.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let artworkData = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }.pngData())
        let expectedBackdrop = try XCTUnwrap(AlbumArtworkBackdrop.extract(from: artworkData))
        let track = LocalTrack(id: "broken.mp3", title: "Cached", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, duration: 10, artworkData: artworkData, addedDate: .distantPast)
        let cache = store.appendingPathComponent("tracks.json")
        try JSONEncoder().encode([track]).write(to: cache)
        try Data("invalid audio".utf8).write(to: root.appendingPathComponent(track.id))
        let runtime = LocalLibraryRuntime(
            documents: documents,
            store: store,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: LocalLibrary.playlistLibrary,
            player: LocalLibrary.player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        await runtime.restoreCachedState()
        let restored = try XCTUnwrap(LocalLibrary.songs.first)
        XCTAssertEqual(restored.artworkData, artworkData)
        guard case .image = restored.artwork else { return XCTFail("Inline artwork must be visible on restore") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.appendingPathExtension("startup").path))
        await runtime.refresh()
        XCTAssertEqual(LocalLibrary.songs.map(\.id), [track.id])
        let song = try XCTUnwrap(LocalLibrary.songs.first)
        XCTAssertNil(song.artworkData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(song.artworkURL)), artworkData)
        XCTAssertEqual(song.artworkBackdrop, expectedBackdrop, "Published covers must already have their matching page color")
        XCTAssertEqual(LocalLibrary.albumDetail(song.albumID)?.albumBackdrop, expectedBackdrop)
        var expected = track
        expected.artworkData = nil
        expected.artworkKey = song.artworkURL?.deletingPathExtension().lastPathComponent
        expected.artworkBackdrop = expectedBackdrop
        let sqliteURL = store.appendingPathComponent("tracks.sqlite")
        let saved = try Data(contentsOf: sqliteURL)
        let restoredAfterRefresh = try await LocalLibraryTrackCache().read(from: sqliteURL)
        XCTAssertEqual(restoredAfterRefresh, [expected])
        XCTAssertTrue(runtime.status?.contains("broken.mp3") == true)
        try FileManager.default.removeItem(at: root.appendingPathComponent(track.id))
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await runtime.refresh()
        }
        await cancelled.value
        XCTAssertEqual(LocalLibrary.songs.first?.artworkBackdrop, expectedBackdrop)
        XCTAssertEqual(try Data(contentsOf: sqliteURL), saved)
        await runtime.refresh()
        XCTAssertTrue(LocalLibrary.songs.isEmpty)
        let restoredAfterRemoval = try await LocalLibraryTrackCache().read(from: sqliteURL)
        XCTAssertEqual(restoredAfterRemoval, [])
    }

    func testInitialFailureReleasesShelfAndReportsError() async throws {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: documents)
        defer { try? FileManager.default.removeItem(at: documents) }
        let runtime = LocalLibraryRuntime(
            documents: documents,
            songLibrary: LocalLibrary.songLibrary,
            playlistLibrary: LocalLibrary.playlistLibrary,
            player: LocalLibrary.player,
            favoriteAlbums: LocalLibrary.favoriteAlbums,
            pinnedAlbums: LocalLibrary.pinnedAlbums,
            deletedAlbums: LocalLibrary.deletedAlbums,
            onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
        await runtime.refresh()
        XCTAssertTrue(runtime.isInitialLibraryReady)
        XCTAssertNotNil(runtime.status)
    }

    func testMissingOrCorruptCacheDoesNotErasePlaylistReferences() async throws {
        for corrupt in [false, true] {
            let documents = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: documents); LocalLibrary.songLibrary.replace([]) }
            let root = try LocalMusicScanner.prepareDirectory(documents: documents)
            let store = documents.appendingPathComponent("state")
            try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
            let song = LibrarySongItem(id: "song.wav", title: "song", artist: "", album: "", albumArtist: "", trackNumber: 0, artwork: .missing)
            let playlistURL = store.appendingPathComponent("playlists.json")
            let original = PlaylistLibrary(playlists: [])
            original.configurePersistence(url: playlistURL, songs: [song])
            let playlist = try XCTUnwrap(original.createPlaylist(named: "saved", artwork: .playlist, in: nil))
            await original.flushPersistence()
            _ = original.addSongs([song], to: playlist.id)
            await original.flushPersistence()
            let before = try Data(contentsOf: playlistURL)
            if corrupt { try Data("bad cache".utf8).write(to: store.appendingPathComponent("tracks.json")) }
            let restored = PlaylistLibrary(playlists: [])
            let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false)
            let runtime = LocalLibraryRuntime(
                documents: documents,
                store: store,
                songLibrary: LocalLibrary.songLibrary,
                playlistLibrary: restored,
                player: player,
                favoriteAlbums: LocalLibrary.favoriteAlbums,
                pinnedAlbums: LocalLibrary.pinnedAlbums,
                deletedAlbums: LocalLibrary.deletedAlbums,
                onLocalSongsApplied: { LocalLibrary.downloads.setLocalSongs($0) })
            XCTAssertFalse(runtime.isInitialLibraryReady)
            let cancelled = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                await runtime.refresh()
            }
            await cancelled.value
            XCTAssertFalse(runtime.isInitialLibraryReady)
            XCTAssertEqual(try Data(contentsOf: playlistURL), before)
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            do {
                let file = try AVAudioFile(forWriting: root.appendingPathComponent(song.id), settings: format.settings)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
                buffer.frameLength = 4410
                for i in 0..<4410 { buffer.floatChannelData![0][i] = 0 }
                try file.write(from: buffer)
            }
            await runtime.refresh()
            XCTAssertTrue(runtime.isInitialLibraryReady)
            XCTAssertEqual(restored.songs(in: playlist.id).map(\.id), [song.id])
            let reloaded = PlaylistLibrary(playlists: [])
            reloaded.configurePersistence(url: playlistURL, songs: LocalLibrary.songs)
            XCTAssertEqual(reloaded.songs(in: playlist.id).map(\.id), [song.id])
        }
    }
}

@MainActor
final class PinnedOrderStoreTests: XCTestCase {
    private let key = "pinned-order-test"
    private var playlist: PinnedOrderID { .init(kind: .playlist, id: "same/id") }
    private var album: PinnedOrderID { .init(kind: .album, id: "same/id") }
    private var added: PinnedOrderID { .init(kind: .playlist, id: "new") }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "PinnedOrderStoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testLegacyPinsKeepTheirOrderAndDifferentTypesDoNotCollide() throws {
        try withDefaults { defaults in
            defaults.set(["same/id"], forKey: "pinnedAlbums")
            let store = PinnedOrderStore(defaults: defaults, key: key)
            let existing = [playlist, album]
            XCTAssertEqual(store.ordered(existing, id: { $0 }), existing)
            XCTAssertNotEqual(playlist, album)
            XCTAssertNil(defaults.object(forKey: key))
            XCTAssertEqual(defaults.stringArray(forKey: "pinnedAlbums"), ["same/id"])
            XCTAssertEqual(PinnedOrderID(route: .playlist("same/id")), playlist)
            XCTAssertEqual(PinnedOrderID(route: .album("same/id")), album)
            XCTAssertNil(PinnedOrderID(route: .category(.albums)))
        }
    }

    func testMixedReorderPersistsAndNewPinsAppend() throws {
        try withDefaults { defaults in
            let store = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertTrue(store.reorder(visible: [playlist, album], to: [album, playlist]))
            let restored = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertEqual(restored.ordered([playlist, album, added], id: { $0 }), [album, playlist, added])
            XCTAssertEqual(restored.ordered([playlist, added], id: { $0 }), [playlist, added])
            XCTAssertEqual(restored.ordered([playlist, album, added], id: { $0 }), [album, playlist, added])
        }
    }

    func testReorderingDuringPartialLoadPreservesUnavailablePins() throws {
        try withDefaults { defaults in
            let store = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertTrue(store.reorder(visible: [playlist, album, added], to: [playlist, album, added]))
            XCTAssertEqual(store.ordered([], id: { (id: PinnedOrderID) in id }), [])
            XCTAssertTrue(store.reorder(visible: [playlist, added], to: [added, playlist]))
            let restored = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertEqual(restored.ordered([playlist, album, added], id: { $0 }), [added, album, playlist])
        }
    }

    func testInvalidRequestsAndCorruptStorageNeverOverwriteSavedOrder() throws {
        try withDefaults { defaults in
            let store = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertTrue(store.reorder(visible: [playlist, album], to: [album, playlist]))
            let saved = try XCTUnwrap(defaults.data(forKey: key))
            XCTAssertFalse(store.reorder(visible: [playlist, album], to: [playlist, playlist]))
            XCTAssertFalse(store.reorder(visible: [playlist, album], to: [playlist]))
            XCTAssertFalse(store.reorder(visible: [playlist, playlist], to: [playlist, playlist]))
            XCTAssertFalse(store.reorder(visible: [playlist, album], to: [playlist, added]))
            XCTAssertEqual(defaults.data(forKey: key), saved)
            let corrupt = Data("invalid order".utf8)
            defaults.set(corrupt, forKey: key)
            let invalid = PinnedOrderStore(defaults: defaults, key: key)
            XCTAssertEqual(invalid.ordered([playlist, album], id: { $0 }), [playlist, album])
            XCTAssertFalse(invalid.reorder(visible: [playlist, album], to: [album, playlist]))
            XCTAssertEqual(defaults.data(forKey: key), corrupt)
        }
    }
}
