import FrontAMPages
import FrontAMPlayer
import XCTest
@testable import NeoMusic

extension DownloadedLibraryTests {
    func testFavoritesDownloadRemovalIncludesSongsLikedAfterOriginalCollectionDownload() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection]
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)

        func makeRecord(id: Int64, title: String) throws -> (NeteaseDownloadRecord, String) {
            let rel = "网易云/Album [1]/\(title) [\(id)].flac"
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio-\(id)".utf8).write(to: file)
            let record = NeteaseDownloadRecord(
                metadata: .init(
                    song: .init(id: id, title: title, artist: "Artist", album: "Album", artworkURL: nil, duration: 180, albumID: 1),
                    albumArtist: "Artist",
                    trackNumber: Int(id),
                    discNumber: 1
                ),
                relativePath: rel,
                lyricsRelativePath: nil,
                quality: .lossless,
                downloadedAt: Date(),
                ownerID: 42
            )
            return (record, rel)
        }

        let (rec1, path1) = try makeRecord(id: 101, title: "Old1")
        let (rec2, path2) = try makeRecord(id: 102, title: "Old2")
        let (rec3, path3) = try makeRecord(id: 103, title: "AddedLater")

        // Original Favorites download snapshot only recorded [101, 102].
        let favCollection = NeteaseDownloadCollection(
            kind: .playlist, id: 900, ownerID: 42, title: "喜爱歌曲", artist: "Me",
            orderedSongIDs: [101, 102]
        )
        try AtomicJSONStore.write(
            DownloadIndex(records: [rec1, rec2, rec3], collections: [favCollection]),
            to: root.appending(path: "index.json")
        )

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let online = NeteaseMusicStore(directory: root.appending(path: "Online"))
        online.playlists = [.init(id: 900, title: "Favorites", creator: "Me", creatorID: 42, artworkURL: nil,
                                  trackCount: 3, isFavorites: true)]
        let session = try NeteaseSavedSession(profile: .init(userID: 42, nickname: "Me", avatarURL: nil),
                                              credential: .init(musicU: "test-secret"))
        let account = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: online, downloads: store
        )
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        let fav1 = LibrarySongItem(id: "netease:42:101", title: "Old1", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing, isFavorite: true)
        let fav2 = LibrarySongItem(id: "netease:42:102", title: "Old2", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 2, artwork: .missing, isFavorite: true)
        let fav3 = LibrarySongItem(id: "netease:42:103", title: "AddedLater", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 3, artwork: .missing, isFavorite: true)
        app.playlistLibrary.setPlaylistDetailReceived(true, for: "favorites")
        app.songLibrary.replaceOnline([fav1, fav2, fav3])
        await store.activate(session)
        await integration.restore()

        XCTAssertTrue(app.collectionDownloads?.canRemoveDownloadedCollection(.playlist("favorites")) == true)
        XCTAssertEqual(app.collectionDownloads?.downloadedState(for: .playlist("favorites")), true)

        XCTAssertTrue(app.collectionDownloads?.removeDownloadedCollection(.playlist("favorites")) == true)
        let pendingIDs = Set(app.downloads.pendingRemoval.map(\.id))
        XCTAssertEqual(pendingIDs, Set(["netease:42:101", "netease:42:102", "netease:42:103"]))

        // Removing from "已下载 -> 喜爱歌曲" must also include all currently liked downloaded songs.
        app.downloads.cancelRemoval()
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("favorites"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), Set(["netease:42:101", "netease:42:102", "netease:42:103"]))

        app.downloads.cancelRemoval()
        app.songLibrary.replaceOnline([fav2, fav3])
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("favorites"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), ["netease:42:102", "netease:42:103"])

        // If a 4th song is liked but NOT downloaded yet, downloadedState and collectionState must both report incomplete
        // so the download button and menu become clickable again.
        let fav4 = LibrarySongItem(id: "netease:42:104", title: "NotDownloaded", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 4, artwork: .missing, isFavorite: true)
        app.songLibrary.replaceOnline([fav1, fav2, fav3, fav4])
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(app.collectionDownloads?.downloadedState(for: .playlist("favorites")), false)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.isComplete, false)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.totalCount, 4)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.completedCount, 3)
        XCTAssertTrue(app.collectionDownloads?.canRemoveDownloadedCollection(.playlist("favorites")) == true)
        withExtendedLifetime(integration) {}
    }

    func testOnlinePlaylistBecomesDownloadableAgainWhenNewSongAddedAfterDownload() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection]
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)

        func makeRecord(id: Int64, title: String) throws -> (NeteaseDownloadRecord, String) {
            let rel = "网易云/Album [1]/\(title) [\(id)].flac"
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio-\(id)".utf8).write(to: file)
            let record = NeteaseDownloadRecord(
                metadata: .init(
                    song: .init(id: id, title: title, artist: "Artist", album: "Album", artworkURL: nil, duration: 180, albumID: 1),
                    albumArtist: "Artist", trackNumber: Int(id), discNumber: 1
                ),
                relativePath: rel, lyricsRelativePath: nil, quality: .lossless,
                downloadedAt: Date(), ownerID: 42
            )
            return (record, rel)
        }

        let (rec1, path1) = try makeRecord(id: 201, title: "Track1")
        let (rec2, path2) = try makeRecord(id: 202, title: "Track2")
        let (rec4, path4) = try makeRecord(id: 204, title: "AddedLater")
        let collection = NeteaseDownloadCollection(
            kind: .playlist, id: 888, ownerID: 42, title: "My Online Playlist", artist: "Me",
            orderedSongIDs: [201, 202]
        )
        try AtomicJSONStore.write(
            DownloadIndex(records: [rec1, rec2, rec4], collections: [collection]),
            to: root.appending(path: "index.json")
        )

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let session = try NeteaseSavedSession(profile: .init(userID: 42, nickname: "Me", avatarURL: nil),
                                              credential: .init(musicU: "test-secret"))
        let account = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        let playlistID = "netease-playlist:42:888"
        let route = LibraryRoute.playlist(playlistID)
        let item = LibraryPlaylistItem(id: playlistID, title: "My Online Playlist", artwork: .playlist, sourceOwnerID: "42")
        let s1 = song("netease:42:201", title: "Track1")
        let s2 = song("netease:42:202", title: "Track2")
        let s3 = song("netease:42:203", title: "NewTrack3")
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s1, s2]], ownerID: "42")
        await store.activate(session)
        await integration.restore()

        XCTAssertEqual(app.downloads.collectionState(of: route)?.isComplete, true)
        XCTAssertEqual(app.collectionDownloads?.downloadedState(for: route), true)

        // Add a 3rd un-downloaded song to the online playlist.
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s1, s2, s3]], ownerID: "42")
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(app.downloads.collectionState(of: route)?.isComplete, false)
        XCTAssertEqual(app.downloads.collectionState(of: route)?.totalCount, 3)
        XCTAssertEqual(app.downloads.collectionState(of: route)?.completedCount, 2)
        XCTAssertEqual(app.collectionDownloads?.downloadedState(for: route), false)
        XCTAssertTrue(app.collectionDownloads?.canDownloadCollection(route) == true)
        XCTAssertTrue(app.collectionDownloads?.canRemoveDownloadedCollection(route) == true)
        // The original snapshot is [201, 202]. The live list has dropped 201.
        let s4 = song("netease:42:204", title: "AddedLater")
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s2, s3, s4]], ownerID: "42")
        XCTAssertTrue(app.collectionDownloads?.removeDownloadedCollection(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), ["netease:42:202", "netease:42:204"])
        app.downloads.cancelRemoval()

        app.playlistLibrary.setOnlineHasMore(playlistID, true, totalCount: 5)
        XCTAssertTrue(app.collectionDownloads?.removeDownloadedCollection(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), ["netease:42:201", "netease:42:202", "netease:42:204"])
        app.downloads.cancelRemoval()

        app.playlistLibrary.setOnlineHasMore(playlistID, false, totalCount: 0)
        app.playlistLibrary.updateOnlineSongs(playlistID: playlistID, songs: [], error: nil, loading: false)
        app.playlistLibrary.setPlaylistDetailReceived(true, for: playlistID)
        XCTAssertFalse(app.collectionDownloads?.canRemoveDownloadedCollection(route) == true)
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("downloaded:playlist:888"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), ["netease:42:201", "netease:42:202"])
        app.downloads.cancelRemoval()

        app.playlistLibrary.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        XCTAssertTrue(app.collectionDownloads?.removeDownloadedCollection(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), ["netease:42:201", "netease:42:202"])
        withExtendedLifetime(integration) {}
    }

    func testFailedPlaylistEditPreservesDownloadsAndConfirmedEditStopsOnlyUnfinishedJobs() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection]
            let jobs: [NeteaseDownloadJob]
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)

        func makeMetadata(id: Int64, title: String, albumID: Int64) -> NeteaseDownloadSong {
            .init(
                song: .init(id: id, title: title, artist: "Artist", album: "Album \(albumID)", artworkURL: nil, duration: 180, albumID: albumID),
                albumArtist: "Artist", trackNumber: Int(id), discNumber: 1
            )
        }

        func makeRecord(id: Int64, title: String, albumID: Int64) throws -> (NeteaseDownloadRecord, String, URL) {
            let rel = "网易云/Album \(albumID) [\(albumID)]/\(title) [\(id)].flac"
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("audio-\(id)".utf8).write(to: file)
            let record = NeteaseDownloadRecord(
                metadata: makeMetadata(id: id, title: title, albumID: albumID),
                relativePath: rel, lyricsRelativePath: nil, quality: .lossless,
                downloadedAt: Date(), ownerID: 42
            )
            return (record, rel, file)
        }

        // 301: already downloaded, only in playlist 777
        // 302: already downloaded, ALSO in downloaded album 55 (must be protected!)
        // 303: still queued in playlist 777
        // 304: still queued in playlist 777 (stays in playlist)
        let (rec1, path1, file1) = try makeRecord(id: 301, title: "DoneOnlyInPlaylist", albumID: 10)
        let (rec2, path2, file2) = try makeRecord(id: 302, title: "DoneSharedWithAlbum", albumID: 55)
        let detail = #"{"code":200,"playlist":{"id":777,"name":"List","creator":{"userId":42},"specialType":0,"trackCount":4,"trackIds":[{"id":301},{"id":302},{"id":303},{"id":304}]}}"#
        let metadata = #"{"code":200,"songs":[{"id":301,"name":"First"},{"id":302,"name":"Second"},{"id":303,"name":"Third"},{"id":304,"name":"Fourth"}]}"#
        let updated = #"{"code":200,"playlist":{"id":777,"name":"List","creator":{"userId":42},"specialType":0,"trackCount":1,"trackIds":[{"id":304}],"tracks":[{"id":304,"name":"Fourth"}]}}"#
        let session = NeteaseReplySequenceProtocol.session([
            detail, metadata, // Download planning
            detail, #"{"code":400}"#, detail, metadata, // Rejected edit and refresh
            detail, #"{"code":200}"#, updated, updated // Confirmed edit and verification
        ])
        defer { session.invalidateAndCancel() }
        let client = NeteaseMusicClient(transport: NeteaseAccountClient(session: session))
        let saved = NeteaseSavedSession(profile: .init(userID: 42, nickname: "Me", avatarURL: nil),
                                        credential: try NeteaseCredential(musicU: "test"))
        let online = NeteaseMusicStore(client: client, directory: root.appending(path: "Online"))
        let albumCollection = NeteaseDownloadCollection(
            kind: .album, id: 55, ownerID: 42, title: "Album 55", artist: "Artist",
            orderedSongIDs: [302]
        )
        try AtomicJSONStore.write(
            DownloadIndex(records: [rec1, rec2], collections: [albumCollection], jobs: []),
            to: root.appending(path: "index.json")
        )

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(client: client, directory: root, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(
            readSession: { saved }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: online, downloads: store
        )
        await account.restoreCachedContent()
        await account.resumeRestoredDownloads()
        store.changingNetwork = true // Hold transfers in the queue while using the real planner.
        let list = NeteaseMusicPlaylist(id: 777, title: "List", creator: "Me", creatorID: 42,
                                       artworkURL: nil, trackCount: 4, isFavorites: false, specialType: 0)
        online.playlists = [list]
        online.apply(.init(playlist: list, songs: [], addedTimes: [:], trackIDs: [301, 302, 303, 304]), persist: false)
        let app = AppContainer()
        app.playlistLibrary.configurePersistence(url: root.appending(path: "playlists.json"), songs: [])
        let writer = OnlineLibraryIntegration(account: account, container: app)
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        let playlistID = "netease-playlist:42:777"
        let route = LibraryRoute.playlist(playlistID)
        let item = LibraryPlaylistItem(id: playlistID, title: "DownloadingList", artwork: .playlist, sourceOwnerID: "42")
        let s1 = song("netease:42:301", title: "DoneOnlyInPlaylist")
        let s2 = song("netease:42:302", title: "DoneSharedWithAlbum")
        let s3 = song("netease:42:303", title: "QueuedRemoved")
        let s4 = song("netease:42:304", title: "QueuedKept")
        app.songLibrary.replace([song(path1, title: "DoneOnlyInPlaylist"), song(path2, title: "DoneSharedWithAlbum")])
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s1, s2, s3, s4]], ownerID: "42")
        try await store.enqueuePlaylist(id: 777)
        await integration.restore()

        XCTAssertEqual(app.downloads.collectionState(of: route)?.isActive, true)
        XCTAssertNotNil(store.records[301])
        XCTAssertNotNil(store.records[302])
        XCTAssertEqual(store.states[303], .queued)
        XCTAssertEqual(store.states[304], .queued)

        let edit = AccountPlaylistEdit.order(original: [s1.id, s2.id, s3.id, s4.id], tracks: [s4])
        do {
            try await writer.apply(edit, to: playlistID)
            XCTFail("The first remote edit must fail")
        } catch let error as NeteaseWebResponseError {
            XCTAssertEqual(error.code, 400)
        }
        await integration.finishPendingMetadataPublication()
        XCTAssertEqual(store.collections["playlist:777"]?.orderedSongIDs, [301, 302, 303, 304])
        XCTAssertEqual(store.states[303], .queued)
        XCTAssertEqual(store.records[301]?.relativePath, path1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file1.path))

        try await writer.apply(edit, to: playlistID)
        for _ in 0..<40 where store.states[303] != nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(store.records[301]?.relativePath, path1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file1.path))
        XCTAssertNotNil(store.records[302], "Song still referenced by downloaded album 55 must be kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file2.path))
        XCTAssertNil(store.states[303], "Queued song removed mid-download must be cancelled")
        XCTAssertEqual(store.states[304], .queued, "Remaining song must keep downloading")
        XCTAssertEqual(store.collections["playlist:777"]?.orderedSongIDs, [304])
        await store.waitForProcessing()
        await integration.finishPendingMetadataPublication()
        withExtendedLifetime(integration) {}
    }
}
