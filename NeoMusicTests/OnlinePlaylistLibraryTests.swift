import XCTest
@testable import NeoMusic

@MainActor final class OnlinePlaylistLibraryTests: XCTestCase {
    func testDeviceTracksFollowCloudOrderAndStayWithTheirAccountAcrossRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let audio = root.appendingPathComponent("B.m4a")
        try Data([1]).write(to: audio)
        let url = root.appendingPathComponent("playlists.json")
        var playlist = LibraryPlaylistItem(id: "cloud:1:42", title: "Mix", artwork: .playlist, sourceOwnerID: "1")
        playlist.isAccountEditable = true
        let remote = ["A", "C"].map(LibrarySongItem.unavailable)
        let local = LibrarySongItem.unavailable("B.m4a")
        let first = PlaylistLibrary(playlists: [])
        XCTAssertTrue(first.configurePersistence(url: url, songs: [local]))
        first.replaceOnlinePlaylists(items: [playlist], songs: [playlist.id: remote], ownerID: "1")
        let records = PlaylistLocalTrack.capture(["A", local.id, "C"], localIDs: [local.id])
        try await first.saveLocalTracks(records, in: playlist.id)
        XCTAssertEqual(first.songs(in: playlist.id).map(\.id), ["A", local.id, "C"])
        first.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "2")
        XCTAssertTrue(first.songs(in: playlist.id).isEmpty)
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [local]))
        restored.replaceOnlinePlaylists(items: [playlist], songs: [playlist.id: Array(remote.reversed())], ownerID: "1")
        XCTAssertEqual(restored.songs(in: playlist.id).map(\.id), [local.id, "C", "A"])
        restored.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        XCTAssertNil(restored.playlist(playlist.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        await restored.flushPersistence()
    }

    func testAwaitingInitialOnlineDetailUsesPageAvailabilityIndependentlyOfArtwork() {
        let library = PlaylistLibrary(playlists: [])
        let item = LibraryPlaylistItem(id: "home:playlist:7", title: "Playlist", artwork: .playlist, sourceOwnerID: "1")
        library.setExternalCollection(item: item, songs: [])
        XCTAssertTrue(library.isAwaitingInitialOnlineDetail(for: item))

        func detail(total: Int, loaded: Int) -> NeteasePlaylistDetail {
            let ids = (1...total).map(Int64.init)
            let songs = ids.prefix(loaded).map {
                NeteaseMusicSong(id: $0, title: "Song", artist: "Artist", album: "Album", artworkURL: nil, duration: 60)
            }
            return NeteasePlaylistDetail(playlist: .init(id: 7, title: "Playlist", creator: "Owner", creatorID: 1,
                                                  artworkURL: nil, trackCount: total, isFavorites: false),
                                  songs: songs, addedTimes: [:], trackIDs: ids,
                                  loadedTrackCount: loaded)
        }

        library.setExternalCollection(item: item, songs: [.unavailable("cached")])
        for total in [81, 108] {
            let probe = detail(total: total, loaded: 1)
            library.setPlaylistDetailReceived(probe.hasInitialPage, for: item.id)
            XCTAssertTrue(library.isAwaitingInitialOnlineDetail(for: item))
        }
        XCTAssertFalse(detail(total: 108, loaded: 99).hasInitialPage)
        for total in [1, 81, 108] {
            let firstPage = detail(total: total, loaded: min(total, 100))
            library.setPlaylistDetailReceived(firstPage.hasInitialPage, for: item.id)
            XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))
        }

        library.setPlaylistDetailReceived(false, for: item.id)

        library.setExternalCollection(item: item, songs: [], error: "Offline")
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))

        library.setPlaylistDetailReceived(true, for: item.id)
        library.setExternalCollection(item: item, songs: [])
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: item))

        let local = LibraryPlaylistItem(id: "local", title: "Local", artwork: .playlist)
        XCTAssertFalse(library.isAwaitingInitialOnlineDetail(for: local))
    }

    func testOnlineMirrorIsReadOnlyAndLocalReferencesSurviveScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = LibraryPlaylistItem(id: "local", title: "Local", artwork: .playlist)
        let library = PlaylistLibrary(playlists: [local])
        let url = root.appendingPathComponent("playlists.json")
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        let online = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        let song = LibrarySongItem(id: "netease:1:3", title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        library.replaceOnlinePlaylists(items: [online], songs: [online.id: [song]], ownerID: "1")
        await library.flushPersistence()
        XCTAssertFalse(library.canDelete(online.id))
        XCTAssertEqual(library.addSongs([song], to: online.id), 0)
        await library.flushPersistence()
        XCTAssertEqual(library.addSongs([song], to: local.id), 1)
        await library.flushPersistence()
        library.reconcileSongs([])
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: local.id).map(\.id), [song.id])
        let saved = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.playlists.map(\.id), ["local"])
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await library.flushPersistence()
        XCTAssertNil(library.playlist(online.id))
        XCTAssertEqual(library.songs(in: local.id).map(\.id), [song.id])
    }

    func testPreferenceRestoreAndOnlineRefreshPreserveLocalEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let item = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        let first = PlaylistLibrary(playlists: [])
        XCTAssertTrue(first.configurePersistence(url: url, songs: []))
        first.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await first.flushPersistence()
        first.togglePin(item.id)
        await first.flushPersistence()
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        restored.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await restored.flushPersistence()
        XCTAssertEqual(restored.playlist(item.id)?.isPinned, true)
        restored.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await restored.flushPersistence()
        XCTAssertEqual(restored.playlist(item.id)?.isPinned, true)
        let local = try XCTUnwrap(restored.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        await restored.flushPersistence()
        let song = LibrarySongItem(id: "file.mp3", title: "Local", artist: "", album: "", albumArtist: "", trackNumber: 1, artwork: .missing)
        restored.addSongs([song], to: local.id)
        await restored.flushPersistence()
        restored.reconcileOnlineSongs([])
        XCTAssertEqual(restored.songs(in: local.id).map(\.id), [song.id])
    }

    func testOnlineDiscoveryAndPlayDatesSurviveRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let item = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await library.flushPersistence()
        let firstSeen = try XCTUnwrap(library.playlist(item.id)?.addedAt)
        library.markPlayed(item.id)
        let played = try XCTUnwrap(library.playlist(item.id)?.lastPlayedAt)
        library.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlist(item.id)?.addedAt, firstSeen)
        XCTAssertEqual(library.playlist(item.id)?.lastPlayedAt, played)
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: nil, loading: true)
        XCTAssertFalse(library.loadedOnlinePlaylistIDs.contains(item.id))
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: nil, loading: false)
        XCTAssertTrue(library.loadedOnlinePlaylistIDs.contains(item.id))
        library.updateOnlineSongs(playlistID: item.id, songs: [], error: "Failed", loading: false)
        XCTAssertFalse(library.loadedOnlinePlaylistIDs.contains(item.id))
    }

    func testOnlineFolderDeletionAndAccountPreferences() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PlaylistLibrary(playlists: [])
        XCTAssertTrue(library.configurePersistence(url: root.appendingPathComponent("playlists.json"), songs: []))
        let online = LibraryPlaylistItem(id: "netease-playlist:1:2", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceOnlinePlaylists(items: [online], songs: [:], ownerID: "1")
        await library.flushPersistence()
        library.togglePin(online.id)
        await library.flushPersistence()
        let folder = library.createFolder(named: "Folder", in: nil)
        await library.flushPersistence()
        library.move(playlistID: online.id, to: folder.id)
        await library.flushPersistence()
        library.deleteFolder(folder.id)
        await library.flushPersistence()
        XCTAssertNotNil(library.playlist(online.id))
        XCTAssertNil(library.folderID(of: online.id))
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await library.flushPersistence()
        library.replaceOnlinePlaylists(items: [online], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.playlist(online.id)?.isPinned, true)
        XCTAssertNil(library.folderID(of: online.id))
    }
}
