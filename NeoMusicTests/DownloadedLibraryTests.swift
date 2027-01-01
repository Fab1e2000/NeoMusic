import FrontAMPages
import FrontAMPlayer
import XCTest
import UIKit
@testable import NeoMusic

@MainActor
final class DownloadedLibraryTests: XCTestCase {
    func song(_ id: String, title: String = "Song") -> LibrarySongItem {
        LibrarySongItem(id: id, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
                        trackNumber: 1, artwork: .missing)
    }

    func testDeletingDownloadOnlyPlaylistRemovesItFromLibrary() {
        let library = PlaylistLibrary(playlists: [])
        var removed: [Int64] = []
        library.configureDownloadHandler(StubPlaylistDownloadHandler(
            canRemoveDownloadedPlaylist: true,
            removeDownloaded: { removed.append($0) }
        ))
        let id = PlaylistRouteIdentity.downloadedID(55)
        library.replaceDownloadedPlaylists(items: [LibraryPlaylistItem(id: id, title: "List", artwork: .playlist)],
                                           songs: [id: [song("netease:7:12")]])
        XCTAssertFalse(library.canDelete(id))
        XCTAssertTrue(library.canDeleteDownloaded(id))
        library.deletePlaylist(id)
        XCTAssertNil(library.playlist(id))
        XCTAssertEqual(removed, [55])
    }

    func testSignedOutSongMenuAddsDownloadedFileIdentityWithOutOfRangeDate() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let path = "网易云/Album [3]/Song [12].flac"
        let file = music.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let record = NeteaseDownloadRecord(metadata: .init(song: .init(id: 12, title: "Song", artist: "Artist",
            album: "Album", artworkURL: nil, duration: 45, albumID: 3), albumArtist: "Artist", trackNumber: 1,
            discNumber: 1), relativePath: path, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(timeIntervalSince1970: 1e100), ownerID: 7)
        try AtomicJSONStore.write(DownloadIndex(records: [record]), to: root.appending(path: "index.json"))
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, downloads: store)
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        let loginPresenter = StubDownloadLoginPresenter {
            XCTFail("Adding a downloaded file to a local playlist requires no account")
        }
        integration.setLoginPresenter(loginPresenter)
        integration.connect()
        await integration.restore()
        XCTAssertTrue(app.catalog.downloadedAlbums.isEmpty, "Do not offer a detail page before its first track is indexed")
        app.songLibrary.replace([song(path)])
        app.downloads.setLocalSongs(app.songLibrary.songs)
        await integration.publishMetadataAsync()
        let album = try XCTUnwrap(app.catalog.downloadedAlbums.first)
        XCTAssertEqual(album.id, "catalog:album:3")
        XCTAssertEqual(album.addedOrder, 0)
        let library = app.playlistLibrary
        let playlistURL = root.appending(path: "playlists.json")
        XCTAssertTrue(library.configurePersistence(url: playlistURL, songs: [song(path)]))
        let playlist = try XCTUnwrap(library.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        let actions = app.songActions(for: .downloadedCategory(.songs))
        for id in [path, OnlineSongIdentity.format(owner: 7, song: 12)] {
            let item = try XCTUnwrap(actions.sections(for: song(id), goToAlbum: {}).flatMap { $0 }
                .first { $0.systemImage == "text.badge.plus" })
            item.perform()
            let pending = try XCTUnwrap(library.pendingAddition)
            XCTAssertEqual(pending.songs.map(\.id), [path])
            XCTAssertFalse(try XCTUnwrap(pending.songs.first).isOnline)
            _ = library.addSongs(pending.songs, to: playlist.id)
        }
        XCTAssertEqual(library.songs(in: playlist.id).map(\.id), [path])
        await library.flushPersistence()
        let reopened = PlaylistLibrary(playlists: [])
        XCTAssertTrue(reopened.configurePersistence(url: playlistURL, songs: [song(path)]))
        XCTAssertEqual(reopened.songs(in: playlist.id).map(\.id), [path])
        library.pendingAddition = nil
        try FileManager.default.removeItem(at: file)
        actions.addToPlaylist(song(path))
        XCTAssertNil(library.pendingAddition)
        XCTAssertNil(account.profile)
        withExtendedLifetime(integration) {}
    }

    func testDownloadedPlaylistMenuPreferencesSurviveRepublishAccountAliasAndRestart() async throws {
        let store = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: store) }
        let url = store.appending(path: "playlists.json")
        let app = AppContainer()
        let library = app.playlistLibrary
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        let id = PlaylistRouteIdentity.downloadedID(42)
        let snapshot = LibraryPlaylistItem(id: id, title: "Download", artwork: .playlist)
        let alias = LibraryPlaylistItem(id: PlaylistRouteIdentity.accountID(owner: 2, playlistID: 42),
            title: "Account alias", artwork: .playlist, sourceOwnerID: "2")
        let track = song("Downloads/track.flac")
        func republish(_ library: PlaylistLibrary, item: LibraryPlaylistItem) {
            library.replaceDownloadedPlaylists(items: [library.applyingDownloadedPreference(to: item)],
                songs: [id: [track]], onlineAliases: [id: alias.id])
        }
        republish(library, item: snapshot)
        library.replaceOnlinePlaylists(items: [alias], songs: [:], ownerID: "2")
        XCTAssertFalse(library.playlists.contains { $0.id == id })
        app.menuActions.togglePin(.playlist(id))
        XCTAssertEqual(library.pinnedPlaylists.filter { $0.id == id }.count, 1)
        XCTAssertEqual(library.playlist(alias.id)?.isPinned, false)
        await library.flushPersistence()

        var renamed = snapshot
        renamed.title = "Updated metadata"
        republish(library, item: renamed)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "3")
        XCTAssertEqual(library.playlist(id)?.title, renamed.title)
        XCTAssertEqual(library.playlist(id)?.isPinned, true)

        let restarted = PlaylistLibrary(playlists: [])
        republish(restarted, item: renamed)
        XCTAssertTrue(restarted.configurePersistence(url: url, songs: [track]))
        XCTAssertEqual(restarted.playlist(id)?.isPinned, true)
        XCTAssertEqual(restarted.songs(in: id).map(\.id), [track.id])
        XCTAssertFalse(try XCTUnwrap(AtomicJSONStore.read(PlaylistLibrary.Snapshot.self, from: url))
            .playlists.contains { $0.id == id })
    }

    func testDownloadedUnmatchedCloudSongDoesNotCreatePlaceholderAlbumOrArtist() async throws {
        try await checkUnmatchedCloudSong(tagged: false)
    }

    func testUnmatchedCloudSongKeepsRealAlbumAndArtist() async throws {
        try await checkUnmatchedCloudSong(tagged: true)
    }

    private func checkUnmatchedCloudSong(tagged: Bool) async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let path = "网易云/未归类单曲 [88001]/01-00 云盘曲目 [88001].flac"
        let file = music.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        // Simulate even a legacy index entry that stored albumID = 0 and "——" placeholders.
        let cloudSong = NeteaseMusicSong(id: 88001, title: "云盘曲目", artist: tagged ? "Indie" : "——", album: tagged ? "Cloud EP" : "——",
            artworkURL: nil, duration: 120, artists: [.init(id: 0, name: "——")], albumID: 0)
        let record = NeteaseDownloadRecord(
            metadata: .init(song: cloudSong, albumArtist: tagged ? "Indie" : "——", trackNumber: 0, discNumber: 1),
            relativePath: path, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(), ownerID: 7)
        try AtomicJSONStore.write(DownloadIndex(records: [record]), to: root.appending(path: "index.json"))
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, downloads: store)
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        let scannedLocal = LibrarySongItem(id: path, title: "云盘曲目", artist: "未知艺人", album: "未归类单曲 [88001]",
            albumArtist: "未知艺人", trackNumber: 0, artwork: .missing, albumDirectory: "网易云/未归类单曲 [88001]")
        app.songLibrary.replace([scannedLocal])
        app.downloads.setLocalSongs([scannedLocal])
        await integration.restore()

        XCTAssertTrue(app.catalog.downloadedAlbums.isEmpty)
        if tagged {
            XCTAssertEqual(app.downloadedArtists.map(\.name), ["Indie"])
            XCTAssertEqual(app.libraryArtists.map(\.name), ["Indie"])
            let album = try XCTUnwrap(app.downloadedAlbumItems.first)
            XCTAssertEqual(album.title, "Cloud EP")
            XCTAssertNotNil(app.downloadedAlbumDetail(album.id))
            let track = try XCTUnwrap(app.songLibrary.localSong(id: path))
            var opened: [LibraryRoute] = []
            app.songActions(for: .album(album.id)).openAlbum(track) { opened.append($0) }
            app.songActions(for: .album(album.id)).openArtist(track) { opened.append($0) }
            let artist = try XCTUnwrap(app.libraryArtists.first)
            XCTAssertEqual(opened, [.album(album.id), .libraryArtist(artist.id)])
            opened.removeAll()
            let downloaded = app.songActions(for: .downloadedCategory(.songs))
            downloaded.openAlbum(track) { opened.append($0) }
            downloaded.openArtist(track) { opened.append($0) }
            XCTAssertEqual(opened, [.downloadedAlbum(album.id), .downloadedArtist(artist.id)])
            return
        }
        XCTAssertTrue(app.songLibrary.albumIndex.items.isEmpty)
        XCTAssertFalse(app.libraryArtists.contains { $0.name == "——" })
        XCTAssertFalse(app.downloadedArtists.contains { $0.name == "——" })
        let localProjected = try XCTUnwrap(app.songLibrary.song(id: path))
        XCTAssertNil(localProjected.onlineAlbumID)
        XCTAssertTrue(localProjected.artistReferences.isEmpty)

        let playerActions = app.playerActions(navigate: { _, _ in }, openAudioQualitySettings: nil)
        XCTAssertEqual(playerActions.artistNames(for: PlayerTrack(id: path, title: "云盘曲目", artists: "——", albumTitle: "——", coverURL: nil, duration: 120)), [])
        withExtendedLifetime(integration) {}
    }

    func testIndividualDownloadDoesNotActivateCollectionButton() {
        let track = song("netease:7:12")
        let downloads = LibraryDownloads()
        downloads.publish(states: [track.id: .downloading(0.4)], managedSongIDs: [track.id], individualSongIDs: [track.id])
        XCTAssertEqual(downloads.state(of: track.id), .downloading(0.4))
        XCTAssertFalse(downloads.isDownloading([track]))
        XCTAssertEqual(downloads.progress(of: [track]), 0)

        downloads.publish(states: [track.id: .downloading(0.4)], managedSongIDs: [track.id])
        XCTAssertTrue(downloads.isDownloading([track]))
        XCTAssertEqual(downloads.progress(of: [track]), 0.4)
    }

    func testProcessingShowsDownloadedStyleAndCanStillReportFailure() {
        XCTAssertEqual(DownloadMusicIntegration.projectedState(.processing), .downloaded)
        XCTAssertEqual(DownloadMusicIntegration.projectedState(.failed("写入失败")), .failed("写入失败"))
    }

    func testProgressDeltasUpdateEveryOverlappingCollectionIncludingDuplicates() {
        let album = LibraryRoute.album("album"), playlist = LibraryRoute.playlist("list")
        let unrelated = LibraryRoute.playlist("other")
        var mixed = DownloadMusicIntegration.ProgressIndex.Collection(members: [12: 1, 99: 1], totalCount: 3, isResolving: true)
        mixed.adjust(from: nil, to: .downloaded, count: 1)
        var index = DownloadMusicIntegration.ProgressIndex(states: [12: .downloading(0.25), 99: .failed("network")],
            collections: [
                album: .init(members: [12: 2], totalCount: 2, isResolving: false),
                playlist: mixed,
                unrelated: .init(members: [99: 1], totalCount: 1, isResolving: false),
            ])

        let first = index.update(12, to: .downloading(0.5))
        XCTAssertEqual(Set(first.keys), [album, playlist])
        XCTAssertEqual(first[album]?.progress, 0.5)
        XCTAssertEqual(first[album]?.activeCount, 2)
        XCTAssertEqual(first[playlist]?.progress, 0.5)
        XCTAssertEqual(first[playlist]?.completedCount, 1)
        XCTAssertEqual(first[playlist]?.failedCount, 1)
        XCTAssertEqual(first[playlist]?.isResolving, true)
        XCTAssertTrue(index.update(12, to: .downloading(0.5)).isEmpty)

        let complete = index.update(12, to: .downloaded)
        XCTAssertEqual(complete[album]?.completedCount, 2)
        XCTAssertEqual(complete[album]?.activeCount, 0)
        XCTAssertEqual(complete[album]?.progress, 1)
        let retry = index.update(99, to: .waiting)
        XCTAssertEqual(Set(retry.keys), [playlist, unrelated])
        XCTAssertEqual(retry[playlist]?.failedCount, 0)
        XCTAssertEqual(retry[playlist]?.activeCount, 1)
        XCTAssertEqual(retry[unrelated]?.failedCount, 0)
    }

    func testDownloadedSongDeduplicatesCatalogWithoutLosingOnlineLookup() {
        let local = song("Downloads/one.flac")
        let online = song("netease:1:10", title: "Online title")
        let library = SongLibrary(songs: [local])
        library.replaceOnline([online])
        library.replaceExternalSongs([online, song("netease:1:11")])
        var available = true
        library.configureServices(
            downloads: StubManagedDownloadQuery(fileID: { $0 == online.id && available ? local.id : nil }),
            favorites: nil
        )
        library.refreshDownloadPresentation()
        XCTAssertEqual(library.allSongs.map(\.id), [local.id, "netease:1:11"])
        XCTAssertEqual(library.song(id: online.id), online)
        XCTAssertEqual(library.song(id: local.id), local)
        available = false
        library.refreshDownloadPresentation()
        XCTAssertEqual(library.allSongs.map(\.id), [local.id, online.id, "netease:1:11"])
        library.replaceOnline([])
        library.replaceExternalSongs([])
        XCTAssertEqual(library.allSongs, [local])
    }

    func testDownloadedFavoriteRoutesWithoutMutatingLocalImportPreferences() throws {
        let suite = "DownloadedLibraryTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let downloaded = song("Downloads/one.flac"), imported = song("Imported/two.flac")
        let library = SongLibrary(songs: [downloaded, imported], defaults: defaults)
        var requested: [(String, Bool)] = []
        library.configureServices(
            downloads: nil,
            favorites: StubSongFavoriteHandler(downloaded: { song, liked in
                guard song.id == downloaded.id else { return false }
                requested.append((song.id, liked))
                return true
            })
        )
        library.toggleFavorite(downloaded.id)
        XCTAssertEqual(requested.map(\.0), [downloaded.id])
        XCTAssertEqual(requested.map(\.1), [true])
        XCTAssertFalse(try XCTUnwrap(library.song(id: downloaded.id)).isFavorite)
        XCTAssertNil(defaults.array(forKey: "favoriteSongs"))
        library.toggleFavorite(imported.id)
        XCTAssertTrue(try XCTUnwrap(library.song(id: imported.id)).isFavorite)
        XCTAssertEqual(defaults.stringArray(forKey: "favoriteSongs"), [imported.id])
        var confirmed = downloaded
        confirmed.isFavorite = true
        library.updateLocalMetadata([downloaded.id: confirmed])
        XCTAssertTrue(try XCTUnwrap(library.song(id: downloaded.id)).isFavorite)
    }

    func testDownloadedAliasesDeduplicateBeforeLocalScanAndKeepBothLookups() {
        let local = song("Downloads/one.flac")
        let current = song("netease:2:10", title: "Current owner")
        let previous = song("netease:1:10", title: "Previous queue")
        let library = SongLibrary(songs: [])
        library.configureServices(
            downloads: StubManagedDownloadQuery(fileID: { [current.id, previous.id].contains($0) ? local.id : nil }),
            favorites: nil
        )
        library.replaceOnline([current])
        library.replaceExternalSongs([previous, current], source: "downloads")
        XCTAssertEqual(library.allSongs, [current])
        XCTAssertEqual(library.song(id: current.id), current)
        XCTAssertEqual(library.song(id: previous.id), previous)

        library.replace([local])
        XCTAssertEqual(library.allSongs, [local])
        XCTAssertEqual(library.song(id: current.id), current)
        XCTAssertEqual(library.song(id: previous.id), previous)
        XCTAssertEqual(library.song(id: local.id), local)
    }

    func testDownloadedPlaylistSurvivesAccountReplacementAndDeduplicatesOnline() throws {
        let library = PlaylistLibrary(playlists: [.init(id: "local", title: "Local", artwork: .playlist)])
        let track = song("Downloads/one.flac")
        let snapshot = LibraryPlaylistItem(id: "downloaded:playlist:7", title: "Snapshot", artwork: .playlist)
        let online = LibraryPlaylistItem(id: "netease-playlist:1:7", title: "Current", artwork: .playlist, sourceOwnerID: "1")
        library.replaceDownloadedPlaylists(items: [snapshot], songs: [snapshot.id: [track]], onlineAliases: [snapshot.id: online.id])
        XCTAssertEqual(library.playlists.map(\.id), ["local", snapshot.id])
        XCTAssertTrue(try XCTUnwrap(library.playlist(snapshot.id)).isDownloadedSnapshot)
        library.replaceOnlinePlaylists(items: [online], songs: [online.id: [song("netease:1:10")]], ownerID: "1")
        XCTAssertEqual(library.playlists.map(\.id), ["local", online.id])
        XCTAssertEqual(library.songs(in: snapshot.id), [track])
        XCTAssertNotNil(library.playlist(snapshot.id))
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        XCTAssertEqual(library.playlists.map(\.id), ["local", snapshot.id])
        XCTAssertEqual(library.songs(in: snapshot.id), [track])
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "2")
        XCTAssertEqual(library.songs(in: snapshot.id), [track])
        library.replaceDownloadedPlaylists(items: [], songs: [:])
        XCTAssertEqual(library.playlists.map(\.id), ["local"])
        XCTAssertNil(library.playlist(snapshot.id))
        XCTAssertEqual(library.songs(in: snapshot.id), [])
    }

    func testOfflinePlayMenusUseDownloadedTracksFromSnapshotsAndPartialLists() {
        let app = AppContainer(), library = app.playlistLibrary
        let track = song("netease:1:10"), stream = song("netease:1:11")
        let snapshot = LibraryPlaylistItem(id: "downloaded:playlist:7", title: "Snapshot", artwork: .playlist)
        let online = LibraryPlaylistItem(id: "netease-playlist:1:7", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceDownloadedPlaylists(items: [snapshot], songs: [snapshot.id: [track]], onlineAliases: [snapshot.id: online.id])
        library.replaceOnlinePlaylists(items: [online], songs: [online.id: [stream, track]], ownerID: "1")
        library.loadedOnlinePlaylistIDs.insert(online.id)
        library.configureOnlineService(StubPlaylistOnlineService(complete: { _ in
            XCTFail("Requested tracks while offline")
            return false
        }))
        app.player.configureOfflineSongs { $0 == track.id ? track : nil }
        var denied = 0
        var feedback: [LibraryHaptics.Feedback] = []
        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denied += 1 })) {
            LibraryHaptics.$output.withValue(.init { feedback.append($0) }) {
                app.menuActions.play(.playlist(snapshot.id), false)
                XCTAssertEqual(app.player.queue.map(\.id), [track.id])
                app.menuActions.play(.playlist(online.id), true)
                XCTAssertEqual(app.player.queue.map(\.id), [track.id])
                library.setOnlineHasMore(online.id, true)
                app.menuActions.play(.playlist(online.id), false)
                app.menuActions.play(.playlist(online.id), true)
                XCTAssertEqual(app.player.queue.map(\.id), [track.id])
                XCTAssertEqual(denied, 0)
                app.player.configureOfflineSongs { _ in nil }
                app.menuActions.play(.playlist(online.id), false)
                XCTAssertEqual(denied, 1)
                XCTAssertEqual(feedback, [.impact, .impact, .impact, .impact])
            }
        }
    }

    func testOfflineCollectionMenusPublishOnlyCompletedQueueActions() throws {
        let app = AppContainer(), library = app.playlistLibrary
        let remote = song("netease:1:10"), local = song("Imported/one.flac")
        let online = LibraryPlaylistItem(id: "netease-playlist:1:7", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        library.replaceOnlinePlaylists(items: [online], songs: [online.id: [remote]], ownerID: "1")
        library.setOnlineHasMore(online.id, true)
        library.configureOnlineService(StubPlaylistOnlineService(complete: { _ in
            XCTFail("Requested tracks while offline")
            return false
        }))
        let snapshot = LibraryPlaylistItem(id: "downloaded:playlist:8", title: "Snapshot", artwork: .playlist)
        library.replaceDownloadedPlaylists(items: [snapshot], songs: [snapshot.id: [local]], onlineAliases: [:])
        let localPlaylist = try XCTUnwrap(library.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        XCTAssertEqual(library.addSongs([local], to: localPlaylist.id), 1)
        app.songLibrary.replace([local])
        let album = try XCTUnwrap(app.albums.first { $0.id == local.albumID })

        let first = "text.line.first.and.arrowtriangle.forward"
        let last = "text.line.last.and.arrowtriangle.forward"
        func select(_ icon: String, in item: LibraryShelfItem, route: LibraryRoute) throws {
            let items = app.menuActions.sections(for: item, route: route).flatMap { $0 }
            try XCTUnwrap(items.first { $0.systemImage == icon }).perform()
        }
        var denied = 0
        var pulses: [LibraryHaptics.Feedback] = []
        try LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: { denied += 1 })) {
            try LibraryHaptics.$output.withValue(.init { pulses.append($0) }) {
                let route = LibraryRoute.playlist(online.id)
                try select(first, in: online.shelfItem, route: route)
                try select(last, in: online.shelfItem, route: route)
                app.menuActions.addToPlaylist(route)
                XCTAssertEqual(denied, 3)
                XCTAssertNil(library.pendingAddition)
                XCTAssertNil(app.toasts.current)
                XCTAssertTrue(app.player.queue.isEmpty)
                XCTAssertTrue(pulses.isEmpty)

                for item in [snapshot.shelfItem, localPlaylist.shelfItem, album] {
                    let route = try XCTUnwrap(item.route)
                    let count = pulses.count
                    try select(first, in: item, route: route)
                    XCTAssertEqual(app.toasts.current?.toast.title, LibraryToast.playingNext.title)
                    try select(last, in: item, route: route)
                    XCTAssertEqual(app.toasts.current?.toast.title, LibraryToast.addedToQueue.title)
                    XCTAssertEqual(Array(pulses.dropFirst(count)), [.impact, .impact])
                }
                XCTAssertEqual(app.player.queue.map(\.id), Array(repeating: local.id, count: 6))
                app.player.configureOfflineSongs { $0 == remote.id ? remote : nil }
                try select(last, in: online.shelfItem, route: route)
                app.menuActions.addToPlaylist(route)
                XCTAssertEqual(library.pendingAddition?.songs.map(\.id), [remote.id])
                XCTAssertEqual(app.player.queue.last?.id, remote.id)
                XCTAssertEqual(denied, 3)
            }
        }
    }

    func testOnlineQueueMenuReportsLoadFailureWithoutAnnouncingInsertion() async throws {
        let app = AppContainer(), library = app.playlistLibrary
        let item = LibraryPlaylistItem(id: "netease-playlist:1:7", title: "Online", artwork: .playlist, sourceOwnerID: "1")
        let route = LibraryRoute.playlist(item.id)
        library.replaceOnlinePlaylists(items: [item], songs: [item.id: [song("netease:1:10")]], ownerID: "1")
        library.setOnlineHasMore(item.id, true)
        library.configureOnlineService(StubPlaylistOnlineService(complete: { _ in false }))
        let action = try XCTUnwrap(app.menuActions.sections(for: item.shelfItem, route: route)
            .flatMap { $0 }.first { $0.systemImage == "text.line.first.and.arrowtriangle.forward" })
        let failure = expectation(description: "Load failure")
        var pulses: [LibraryHaptics.Feedback] = []
        await LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: { XCTFail() })) {
            await LibraryHaptics.$output.withValue(.init { feedback in
                pulses.append(feedback)
                if feedback == .error { failure.fulfill() }
            }) {
                action.perform()
                XCTAssertNil(app.toasts.current)
                XCTAssertTrue(pulses.isEmpty)
                await fulfillment(of: [failure], timeout: 2)
                XCTAssertEqual(pulses, [.error])
                XCTAssertTrue(app.player.queue.isEmpty)
            }
        }
    }

    func testDownloadedSnapshotsStayOutOfEditablePlaylistPersistence() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let track = song("Downloads/one.flac")
        let url = root.appendingPathComponent("playlists.json")
        let library = PlaylistLibrary(playlists: [.init(id: "local", title: "Local", artwork: .playlist)])
        let snapshot = LibraryPlaylistItem(id: "downloaded:playlist:7", title: "Snapshot", artwork: .playlist)
        library.replaceDownloadedPlaylists(items: [snapshot], songs: [snapshot.id: [track]])
        XCTAssertTrue(library.configurePersistence(url: url, songs: [track]))
        XCTAssertEqual(library.addSongs([track], to: "local"), 1)
        await library.flushPersistence()
        let saved = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.playlists.map(\.id), ["local"])
        XCTAssertFalse(library.canDelete(snapshot.id))
        XCTAssertEqual(library.addSongs([track], to: snapshot.id), 0)
        await library.flushPersistence()
        XCTAssertNotNil(library.playlist(snapshot.id))
    }

    func testOfflineOnlineReferencesRestoreWithoutAccountAndSurviveSwitch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let online = song("netease:1:10", title: "Downloaded title")
        let original = PlaylistLibrary(playlists: [.init(id: "local", title: "Local", artwork: .playlist)])
        XCTAssertTrue(original.configurePersistence(url: url, songs: []))
        original.restoreOnlineIdentity(ownerID: "1")
        original.addSongs([online], to: "local")
        await original.flushPersistence()
        let restored = PlaylistLibrary(playlists: [])
        var available = true
        restored.configureDownloadHandler(StubPlaylistDownloadHandler(
            offline: { $0 == online.id && available ? online : nil }
        ))
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        XCTAssertEqual(restored.songs(in: "local"), [online])
        restored.restoreOnlineIdentity(ownerID: "2")
        restored.reconcileOnlineSongs([])
        restored.reconcileSongs([])
        await restored.flushPersistence()
        XCTAssertEqual(restored.songs(in: "local"), [online])
        available = false
        restored.reconcileOfflineAvailability()
        XCTAssertEqual(restored.songs(in: "local"), [.unavailable(online.id)])
        available = true
        restored.reconcileOfflineAvailability()
        XCTAssertEqual(restored.songs(in: "local"), [online])
    }

    func testRemovingFileRemapsReferencesAndPersistsOrderIncludingDuplicates() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let file = song("Downloads/one.flac"), imported = song("Imported/two.flac")
        let online = song("netease:1:10", title: "Retained title")
        let library = PlaylistLibrary(playlists: [.init(id: "local", title: "Local", artwork: .playlist)])
        XCTAssertTrue(library.configurePersistence(url: url, songs: [file, imported]))
        library.restoreOnlineIdentity(ownerID: "1")
        library.addSongs([file, imported, online], to: "local")
        await library.flushPersistence()
        let downloaded = LibraryPlaylistItem(id: "downloaded:playlist:7", title: "Snapshot", artwork: .playlist)
        library.replaceDownloadedPlaylists(items: [downloaded], songs: [downloaded.id: [file, imported, file]])

        library.remapSongReferences([file.id: online])
        await library.flushPersistence()
        let expected = [online, imported, online]
        XCTAssertEqual(library.songs(in: "local"), expected)
        XCTAssertEqual(library.songs(in: downloaded.id), expected)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: downloaded.id), expected)
        library.reconcileSongs([imported])
        await library.flushPersistence()
        XCTAssertEqual(library.songs(in: "local"), expected)

        let snapshot = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(snapshot.playlists.map(\.id), ["local"])
        XCTAssertEqual(snapshot.playlists.first?.songs, expected.map(\.id))
        XCTAssertEqual(snapshot.onlineSongs?[online.id]?.song.title, online.title)

        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [imported]))
        restored.restoreOnlineIdentity(ownerID: "1")
        XCTAssertEqual(restored.songs(in: "local"), expected)
    }

    func testLocalPlaylistTitleEditPreservesRepeatedPositionsAndRemovalChecksSnapshot() {
        let library = PlaylistLibrary(playlists: [.init(id: "local", title: "Local", artwork: .playlist)])
        let file = song("Downloads/a.flac"), first = song("a"), second = song("b")
        library.addSongs([first, second, file], to: "local")
        library.remapSongReferences([file.id: first])
        let original = library.songs(in: "local")
        library.savePlaylist("local", title: "Renamed", description: "", showsOnProfile: false, artwork: .playlist, songs: original)
        XCTAssertEqual(library.songs(in: "local").map(\.id), ["a", "b", "a"])

        XCTAssertFalse(library.removeSong(at: 2, from: "local", expectedSongIDs: ["a", "a", "b"]))
        XCTAssertTrue(library.removeSong(at: 2, from: "local", expectedSongIDs: ["a", "b", "a"]))
        XCTAssertEqual(library.songs(in: "local").map(\.id), ["a", "b"])
    }

    func testDownloadedPlaylistProjectionFollowsEditsImmediately() throws {
        let app = AppContainer()
        let library = app.playlistLibrary
        let track = song("Imported/song.flac")
        app.downloads.setLocalSongs([track])
        let playlist = try XCTUnwrap(library.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        XCTAssertFalse(app.downloadedPlaylists.contains { $0.id == playlist.id })

        library.addSongs([track], to: playlist.id)
        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.title, "Local")
        library.renamePlaylist(playlist.id, to: "Renamed")
        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.title, "Renamed")
        library.deletePlaylist(playlist.id)
        XCTAssertFalse(app.downloadedPlaylists.contains { $0.id == playlist.id })
    }

    func testDownloadedPlaylistShelfResolvesOnlyThroughFirstAvailableTrack() throws {
        let app = AppContainer()
        let library = app.playlistLibrary
        let playlist = try XCTUnwrap(library.createPlaylist(named: "Local", artwork: .playlist, in: nil))
        let tracks = (1...64).map { song(OnlineSongIdentity.format(owner: 7, song: Int64($0))) }
        var first = song("Downloads/first.flac")
        first.artwork = .favorites
        let second = song("Downloads/second.flac")
        XCTAssertEqual(library.addSongs(tracks, to: playlist.id), tracks.count)
        app.downloads.setLocalSongs([first, second])

        var resolvedIDs: [String] = []
        let bridge = OnlineBridge(
            songPreparation: StubDownloadSongPreparer(prepareAction: { candidate in
                resolvedIDs.append(candidate.id)
                if candidate.id == tracks[0].id { return nil }
                return candidate.id == tracks[1].id ? first : second
            })
        )
        app.installOnlineBridge(bridge)

        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.artwork, first.artwork)
        XCTAssertEqual(resolvedIDs, tracks.prefix(2).map(\.id))

        resolvedIDs.removeAll()
        app.downloads.setLocalSongs([second])
        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.artwork, second.artwork)
        XCTAssertEqual(resolvedIDs, tracks.prefix(3).map(\.id))
    }

    func testDownloadedAlbumKeepsLibraryMembershipAndUsesDownloadDate() throws {
        let app = AppContainer()
        let older = "catalog:album:2"
        let newer = "catalog:album:4"
        app.catalog.albums = [.init(id: newer, title: "New", artwork: .missing, route: .album(newer),
                                    isInLibrary: true, addedOrder: 1, sourceOwnerID: "12")]
        app.catalog.downloadedAlbums = [
            .init(id: older, title: "Old", artwork: .missing, route: .album(older), isInLibrary: false, addedOrder: 10),
            .init(id: newer, title: "New", artwork: .missing, route: .album(newer), isInLibrary: false, addedOrder: 20)
        ]
        XCTAssertEqual(app.downloadedAlbumItems.map(\.id), [newer, older])
        XCTAssertTrue(try XCTUnwrap(app.downloadedAlbumItems.first).isInLibrary)
        XCTAssertFalse(try XCTUnwrap(app.downloadedAlbumItems.last).isInLibrary)
        XCTAssertTrue(try XCTUnwrap(app.musicPickerSource.albums().first).isInLibrary)
    }

    func testLikedSingleSongDoesNotMarkInferredAlbumAsInLibraryOrLoadWholeAlbum() async throws {
        let app = AppContainer()
        let artistRef = LibraryArtistReference(id: "catalog:artist:42", name: "Artist 42")
        let likedSong = LibrarySongItem(
            id: OnlineSongIdentity.format(owner: 7, song: 1001),
            title: "Single Favorite",
            artist: "Artist 42",
            album: "Unsubscribed Album",
            albumArtist: "Artist 42",
            trackNumber: 1,
            artwork: .missing,
            isFavorite: true,
            onlineAlbumID: 99,
            artistReferences: [artistRef]
        )
        app.songLibrary.replaceOnline([likedSong])
        let artistSession = UUID()
        app.catalog.activeArtistOwner = { "7" }
        app.catalog.activeArtistSession = { artistSession }
        var loadedAlbumIDs: [String] = []
        app.catalog.loadAlbumSongs = { id in
            loadedAlbumIDs.append(id)
            return [
                likedSong,
                LibrarySongItem(
                    id: OnlineSongIdentity.format(owner: 7, song: 1002),
                    title: "Other Track",
                    artist: "Artist 42",
                    album: "Unsubscribed Album",
                    albumArtist: "Artist 42",
                    trackNumber: 2,
                    artwork: .missing,
                    onlineAlbumID: 99,
                    artistReferences: [artistRef]
                )
            ]
        }

        let artist = try XCTUnwrap(app.libraryArtists.first { $0.id.itemID == "catalog:artist:42" })
        let inferredAlbum = try XCTUnwrap(artist.albums.first { $0.id == "catalog:album:99" })
        XCTAssertFalse(inferredAlbum.isInLibrary,
                       "An online album inferred solely from a liked song must not be treated as in-library")

        let task = app.playLibraryArtist(artist.id, shuffled: false)
        await task?.value
        XCTAssertTrue(loadedAlbumIDs.isEmpty, "Playing library artist must not fetch whole unsubscribed albums")
        XCTAssertEqual(app.player.queue.map(\.id), [likedSong.id])
    }

    func testDownloadedAlbumBatchKeepsRequestedOrderAndSkipsUnavailableTracks() throws {
        let suite = "DownloadedAlbumBatch.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppContainer(albumDefaults: defaults)
        func track(_ name: String, number: Int, disc: Int = 1, catalogAlbum: Int64? = nil) -> LibrarySongItem {
            LibrarySongItem(id: "\(name).flac", title: name, artist: "Artist", album: "Album",
                            albumArtist: "Artist", trackNumber: number, artwork: .missing,
                            discNumber: disc, onlineAlbumID: catalogAlbum)
        }
        let first = track("first", number: 2)
        let second = track("second", number: 1, disc: 2)
        let catalog = track("catalog", number: 1, catalogAlbum: 42)
        let hidden = track("hidden", number: 1, catalogAlbum: 43)
        let waiting = track("waiting", number: 1)
        var missing = track("missing", number: 1)
        missing.unavailabilityReason = "Missing"
        app.songLibrary.replace([second, waiting, catalog, hidden, missing, first])
        app.downloads.setLocalSongs([first, second, catalog, hidden, missing])
        app.deletedAlbums.insert(hidden.albumID)

        XCTAssertEqual(app.downloadedAlbumSongs([catalog.albumID, hidden.albumID, "unknown",
                                                first.albumID, catalog.albumID]).map(\.id),
                       [catalog.id, first.id, second.id, catalog.id])
        XCTAssertTrue(app.downloadedAlbumSongs([]).isEmpty)
        app.downloads.setLocalSongs([second, catalog])
        XCTAssertEqual(app.downloadedAlbumSongs([first.albumID]).map(\.id), [second.id])
    }

    func testFavoritesKeepOnlineRowIdentityAcrossDownloadStateChanges() {
        let liked = Date(timeIntervalSince1970: 1_800_000_000)
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        func favorite(_ id: String, _ date: Date) -> LibrarySongItem {
            LibrarySongItem(id: id, title: id, artist: "Artist", album: "Album", albumArtist: "Artist",
                            trackNumber: 1, artwork: .missing, isFavorite: true, favoriteAddedAt: date)
        }
        let local = favorite("网易云/Album [1]/01-01 Song [9].flac", liked)
        let online = favorite("netease:1:9", liked)
        let other = favorite("Imported/other.flac", older)
        let downloadedSongID: (String) -> Int64? = { $0 == local.id ? 9 : nil }
        let expected = [online.id, other.id]

        XCTAssertEqual(LocalLibrary.favoriteRows(online: [online], favorites: [local, other],
                                                 downloadedSongID: downloadedSongID).map(\.id), expected)
        XCTAssertEqual(LocalLibrary.favoriteRows(online: [online], favorites: [online, other],
                                                 downloadedSongID: downloadedSongID).map(\.id), expected)
        XCTAssertEqual(LocalLibrary.favoriteRows(online: [online], favorites: [local, online, other],
                                                 downloadedSongID: downloadedSongID).map(\.id), expected)
        XCTAssertEqual(LocalLibrary.favoriteRows(online: [], favorites: [local, other],
                                                 downloadedSongID: downloadedSongID).map(\.id), [local.id, other.id])
    }

    func testPrepareMetadataPlanKeepsEarliestDownloadedTrackPerAlbum() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        func makeRecord(songID: Int64, albumID: Int64, album: String, downloadedAt: Date) throws -> NeteaseDownloadRecord {
            let path = "网易云/\(album) [\(albumID)]/01-01 Track [\(songID)].flac"
            let file = music.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
            let song = NeteaseMusicSong(id: songID, title: "Track \(songID)", artist: "Artist", album: album,
                                        artworkURL: nil, duration: 180, albumID: albumID)
            return NeteaseDownloadRecord(
                metadata: .init(song: song, albumArtist: "Artist", trackNumber: 1, discNumber: 1),
                relativePath: path, lyricsRelativePath: nil, quality: .lossless,
                downloadedAt: downloadedAt, ownerID: 7
            )
        }

        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)
        let album1First = try makeRecord(songID: 101, albumID: 10, album: "Album A", downloadedAt: t1)
        let album1TieLaterID = try makeRecord(songID: 105, albumID: 10, album: "Album A", downloadedAt: t1)
        let album2First = try makeRecord(songID: 201, albumID: 20, album: "Album B", downloadedAt: t2)
        let album1Later = try makeRecord(songID: 102, albumID: 10, album: "Album A", downloadedAt: t3)

        let plan = DownloadMusicIntegration.prepareMetadataPlan(
            records: [
                album1First.songID: album1First,
                album1TieLaterID.songID: album1TieLaterID,
                album2First.songID: album2First,
                album1Later.songID: album1Later,
            ],
            collections: [:],
            musicDirectory: music
        )

        let byAlbum = Dictionary(uniqueKeysWithValues: plan.albumGroups.map { ($0.albumID, $0.firstRecord) })
        XCTAssertEqual(byAlbum[10]?.songID, 101)
        XCTAssertEqual(byAlbum[10]?.downloadedAt, t1)
        XCTAssertEqual(byAlbum[20]?.songID, 201)
        XCTAssertEqual(byAlbum[20]?.downloadedAt, t2)
    }

    func testDownloadedFilesDoNotCreateTransientLocalAlbumBeforeMetadataPublication() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {}, downloads: store)
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        let genuineLocal = LibrarySongItem(
            id: "Imported/Local Album/01 Track.flac",
            title: "Local Track",
            artist: "Local Artist",
            album: "Local Album",
            albumArtist: "Local Artist",
            trackNumber: 1,
            artwork: .missing,
            albumDirectory: "Imported/Local Album"
        )
        app.songLibrary.replace([genuineLocal])
        XCTAssertEqual(app.songLibrary.albumIndex.items.map(\.title), ["Local Album"])
        let stableIndexID = ObjectIdentifier(app.songLibrary.albumIndex)

        let transientDownload = LibrarySongItem(
            id: "网易云/Album A [10]/01-01 Track [101].flac",
            title: "Downloaded Track",
            artist: "Artist A",
            album: "Album A",
            albumArtist: "Artist A",
            trackNumber: 1,
            artwork: .missing,
            albumDirectory: "网易云/Album A [10]"
        )
        app.songLibrary.replace([genuineLocal, transientDownload])

        XCTAssertEqual(app.songLibrary.albumIndex.items.map(\.title), ["Local Album"])
        XCTAssertEqual(ObjectIdentifier(app.songLibrary.albumIndex), stableIndexID)
        withExtendedLifetime(integration) {}
    }

    func testLocalImportPreservesDownloadedAlbumDetailArtistsAndNoGhostLocalCredits() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)

        let artistA = "NeteaseArtistA-\(UUID().uuidString)"
        let artistB = "NeteaseArtistB-\(UUID().uuidString)"
        let rel1 = "网易云/Album A [10]/01-01 Track [101].wav"
        let rel2 = "网易云/Album B [20]/01-01 Track [201].wav"
        let localRel = "Imported/Local Album/01 Local.wav"
        try PlayerTestFixtures.silentAudio(at: music.appending(path: rel1))
        try PlayerTestFixtures.silentAudio(at: music.appending(path: rel2))
        try PlayerTestFixtures.silentAudio(at: music.appending(path: localRel))

        let record1 = NeteaseDownloadRecord(
            metadata: .init(
                song: .init(id: 101, title: "Song A", artist: artistA, album: "Album A", artworkURL: nil,
                            duration: 180, artists: [.init(id: 501, name: artistA)], albumID: 10),
                albumArtist: artistA, trackNumber: 1, discNumber: 1
            ),
            relativePath: rel1, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(timeIntervalSince1970: 1_700_000_100), ownerID: 7
        )
        let record2 = NeteaseDownloadRecord(
            metadata: .init(
                song: .init(id: 201, title: "Song B", artist: artistB, album: "Album B", artworkURL: nil,
                            duration: 180, artists: [.init(id: 502, name: artistB)], albumID: 20),
                albumArtist: artistB, trackNumber: 1, discNumber: 1
            ),
            relativePath: rel2, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(timeIntervalSince1970: 1_700_000_200), ownerID: 7
        )
        try AtomicJSONStore.write(DownloadIndex(records: [record1, record2]), to: downloadStore.appending(path: "index.json"))

        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let defaults = autoplayTestDefaults()
        let app = AppContainer(albumDefaults: defaults, documents: root, store: localStore)
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()

        await integration.restore()
        await withCheckedContinuation { continuation in
            app.runtime.enqueueImport(rel1) { continuation.resume() }
        }
        await withCheckedContinuation { continuation in
            app.runtime.enqueueImport(localRel) { continuation.resume() }
        }
        await integration.finishPendingMetadataPublication()

        XCTAssertEqual(app.downloadedAlbumDetail("catalog:album:10")?.songs.map(\.id), [rel1])
        XCTAssertNil(app.artistPreferences.localIdentity(for: artistA))

        var detailDuringImport: CollectionDetail?
        var song1DuringImport: LibrarySongItem?
        var song2DuringImport: LibrarySongItem?
        var artistsDuringImport: [LibraryArtistEntry] = []
        var sawPublish = false
        let publishObserver = StubLocalLibraryRuntimeObserver(onPublished: {
            sawPublish = true
            detailDuringImport = app.downloadedAlbumDetail("catalog:album:10")
            song1DuringImport = app.songLibrary.song(id: rel1)
            song2DuringImport = app.songLibrary.song(id: rel2)
            artistsDuringImport = app.downloadedArtists
        })
        app.runtime.addObserver(publishObserver)

        await withCheckedContinuation { continuation in
            app.runtime.enqueueImport(rel2) { continuation.resume() }
        }
        withExtendedLifetime(publishObserver) {}

        XCTAssertTrue(sawPublish)
        XCTAssertEqual(detailDuringImport?.songs.map(\.id), [rel1])
        XCTAssertEqual(song1DuringImport?.onlineAlbumID, 10)
        XCTAssertEqual(song1DuringImport?.artistReferences.map(\.id), ["catalog:artist:501"])
        XCTAssertEqual(song2DuringImport?.onlineAlbumID, 20)
        XCTAssertEqual(song2DuringImport?.artistReferences.map(\.id), ["catalog:artist:502"])
        XCTAssertFalse(artistsDuringImport.contains { entry in
            if case .local = entry.id { return entry.name == artistA || entry.name == artistB }
            return false
        })
        XCTAssertNil(app.artistPreferences.localIdentity(for: artistA))
        XCTAssertNil(app.artistPreferences.localIdentity(for: artistB))
        await integration.finishPendingMetadataPublication()
        withExtendedLifetime(integration) {}
    }

    func testImportingDownloadDoesNotPublishPlaceholderAlbumCardBeforeImportCompletes() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }

        actor ImportGate {
            private var entered = false
            private var released = false
            private var enterWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?

            func pause() async {
                entered = true
                enterWaiter?.resume()
                enterWaiter = nil
                guard !released else { return }
                await withCheckedContinuation { releaseWaiter = $0 }
            }

            func waitUntilPaused() async {
                guard !entered else { return }
                await withCheckedContinuation { enterWaiter = $0 }
            }

            func release() {
                released = true
                releaseWaiter?.resume()
                releaseWaiter = nil
            }
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        let downloadStore = root.appending(path: "Download State")
        // A regular file in place of the index directory makes the first import fail.
        try Data([1]).write(to: localStore)
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)

        let rel = "网易云/New Album [30]/01-01 Track [301].wav"
        try PlayerTestFixtures.silentAudio(at: music.appending(path: rel))
        let record = NeteaseDownloadRecord(
            metadata: .init(
                song: .init(id: 301, title: "New Song", artist: "Artist C", album: "New Album",
                            artworkURL: nil, duration: 180, artists: [.init(id: 503, name: "Artist C")], albumID: 30),
                albumArtist: "Artist C", trackNumber: 1, discNumber: 1
            ),
            relativePath: rel, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(timeIntervalSince1970: 1_700_000_300), ownerID: 7
        )
        try AtomicJSONStore.write(DownloadIndex(records: [record]), to: downloadStore.appending(path: "index.json"))

        let gate = ImportGate()
        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let defaults = autoplayTestDefaults()
        let app = AppContainer(albumDefaults: defaults, documents: root, store: localStore)
        let runtime = LocalLibraryRuntime(
            documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player,
            pinnedAlbums: app.pinnedAlbums, deletedAlbums: app.deletedAlbums,
            defaults: defaults,
            beforeCacheWrite: { await gate.pause() },
            onLocalSongsApplied: app.downloads.setLocalSongs
        )
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        integration.connect()

        await store.restore()
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        store.onFileCommitted?(rel, cover)
        let deadline = ContinuousClock.now + .seconds(3)
        while runtime.status == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(runtime.status)
        await integration.publishMetadataAsync()
        XCTAssertTrue(app.downloadedAlbumItems.isEmpty)

        try FileManager.default.removeItem(at: localStore)
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let refresh = Task { await runtime.refresh() }
        await gate.waitUntilPaused()
        await integration.publishMetadataAsync()

        XCTAssertTrue(app.catalog.downloadedAlbums.isEmpty)
        XCTAssertTrue(app.downloadedAlbumItems.isEmpty)

        await gate.release()
        await refresh.value
        for _ in 0..<100 {
            if !runtime.isScanning, app.songLibrary.localSong(id: rel)?.artworkURL != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        await integration.finishPendingMetadataPublication()

        XCTAssertEqual(app.catalog.downloadedAlbums.map(\.id), ["catalog:album:30"])
        XCTAssertEqual(app.downloadedAlbumDetail("catalog:album:30")?.songs.map(\.id), [rel])
        let cached = try XCTUnwrap(app.songLibrary.localSong(id: rel)?.artworkURL)
        XCTAssertEqual(try Data(contentsOf: cached), cover)
        XCTAssertNotNil(app.catalog.downloadedAlbums.first?.albumBackdrop)
        let reopened = AppContainer(albumDefaults: defaults, documents: root, store: localStore)
        await reopened.runtime.restoreCachedState()
        let restored = try XCTUnwrap(reopened.songLibrary.localSong(id: rel))
        XCTAssertEqual(restored.artworkURL, cached)
        XCTAssertNotNil(restored.artworkBackdrop)
        withExtendedLifetime(integration) {}
    }
}
