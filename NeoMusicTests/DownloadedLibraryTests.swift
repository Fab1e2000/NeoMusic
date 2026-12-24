import FrontAMPages
import FrontAMPlayer
import XCTest
@testable import NeoMusic

@MainActor
final class DownloadedLibraryTests: XCTestCase {
    private func song(_ id: String, title: String = "Song") -> LibrarySongItem {
        LibrarySongItem(id: id, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
                        trackNumber: 1, artwork: .missing)
    }

    func testDeletingDownloadOnlyPlaylistRemovesItFromLibrary() {
        let library = PlaylistLibrary(playlists: [])
        var removed: [Int64] = []
        library.removeDownloadedPlaylist = { removed.append($0) }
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
        integration.requestLogin = { XCTFail("Adding a downloaded file to a local playlist requires no account") }
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)
        await integration.restore()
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
        app.menuActions.toggleFavorite(.playlist(id))
        XCTAssertEqual(library.pinnedPlaylists.filter { $0.id == id }.count, 1)
        XCTAssertEqual(library.playlist(id)?.isFavorite, true)
        XCTAssertEqual(library.playlist(alias.id)?.isFavorite, false)
        await library.flushPersistence()

        var renamed = snapshot
        renamed.title = "Updated metadata"
        republish(library, item: renamed)
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "3")
        XCTAssertEqual(library.playlist(id)?.title, renamed.title)
        XCTAssertEqual(library.playlist(id)?.isPinned, true)
        XCTAssertEqual(library.playlist(id)?.isFavorite, true)

        let restarted = PlaylistLibrary(playlists: [])
        republish(restarted, item: renamed)
        XCTAssertTrue(restarted.configurePersistence(url: url, songs: [track]))
        XCTAssertEqual(restarted.playlist(id)?.isPinned, true)
        XCTAssertEqual(restarted.playlist(id)?.isFavorite, true)
        XCTAssertEqual(restarted.songs(in: id).map(\.id), [track.id])
        XCTAssertFalse(try XCTUnwrap(AtomicJSONStore.read(PlaylistLibrary.Snapshot.self, from: url))
            .playlists.contains { $0.id == id })
    }

    func testDownloadedUnmatchedCloudSongDoesNotCreatePlaceholderAlbumOrArtist() async throws {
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
        let cloudSong = NeteaseMusicSong(id: 88001, title: "云盘曲目", artist: "——", album: "——",
            artworkURL: nil, duration: 120, artists: [.init(id: 0, name: "——")], albumID: 0)
        let record = NeteaseDownloadRecord(
            metadata: .init(song: cloudSong, albumArtist: "——", trackNumber: 0, discNumber: 1),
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
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let scannedLocal = LibrarySongItem(id: path, title: "云盘曲目", artist: "未知艺人", album: "未归类单曲 [88001]",
            albumArtist: "未知艺人", trackNumber: 0, artwork: .missing, albumDirectory: "网易云/未归类单曲 [88001]")
        app.songLibrary.replace([scannedLocal])
        await integration.restore()

        XCTAssertTrue(app.catalog.downloadedAlbums.isEmpty)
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
        library.downloadedFileID = { $0 == online.id && available ? local.id : nil }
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
        library.downloadedFavoriteAction = { song, liked in
            guard song.id == downloaded.id else { return false }
            requested.append((song.id, liked))
            return true
        }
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
        library.downloadedFileID = { [current.id, previous.id].contains($0) ? local.id : nil }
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
        library.completeOnlinePlaylist = { _ in XCTFail("Requested tracks while offline"); return false }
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
        library.completeOnlinePlaylist = { _ in XCTFail("Requested tracks while offline"); return false }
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
        library.completeOnlinePlaylist = { _ in false }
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
        restored.configureOfflineSongs { $0 == online.id && available ? online : nil }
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
        var bridge = OnlineBridge()
        bridge.prepareSongForLibraryAction = { candidate in
            resolvedIDs.append(candidate.id)
            if candidate.id == tracks[0].id { return nil }
            return candidate.id == tracks[1].id ? first : second
        }
        app.installOnlineBridge(bridge)

        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.artwork, first.artwork)
        XCTAssertEqual(resolvedIDs, tracks.prefix(2).map(\.id))

        resolvedIDs.removeAll()
        app.downloads.setLocalSongs([second])
        XCTAssertEqual(app.downloadedPlaylists.first { $0.id == playlist.id }?.artwork, second.artwork)
        XCTAssertEqual(resolvedIDs, tracks.prefix(3).map(\.id))
    }

    func testDownloadedAlbumKeepsAccountFavoriteAndUsesDownloadDate() throws {
        let app = AppContainer()
        let older = "catalog:album:2"
        let newer = "catalog:album:4"
        app.catalog.albums = [.init(id: newer, title: "New", artwork: .missing, route: .album(newer),
                                    isFavorite: true, addedOrder: 1, sourceOwnerID: "12")]
        app.catalog.downloadedAlbums = [
            .init(id: older, title: "Old", artwork: .missing, route: .album(older), addedOrder: 10),
            .init(id: newer, title: "New", artwork: .missing, route: .album(newer), addedOrder: 20)
        ]
        XCTAssertEqual(app.downloadedAlbumItems.map(\.id), [newer, older])
        XCTAssertTrue(try XCTUnwrap(app.downloadedAlbumItems.first).isFavorite)
        XCTAssertTrue(try XCTUnwrap(app.musicPickerSource.albums().first).isFavorite)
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
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: online, downloads: store
        )
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let fav1 = LibrarySongItem(id: "netease:42:101", title: "Old1", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing, isFavorite: true)
        let fav2 = LibrarySongItem(id: "netease:42:102", title: "Old2", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 2, artwork: .missing, isFavorite: true)
        let fav3 = LibrarySongItem(id: "netease:42:103", title: "AddedLater", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 3, artwork: .missing, isFavorite: true)
        app.songLibrary.replace([song(path1, title: "Old1"), song(path2, title: "Old2"), song(path3, title: "AddedLater")])
        app.playlistLibrary.setPlaylistDetailReceived(true, for: "favorites")
        app.songLibrary.replaceOnline([fav1, fav2, fav3])
        await integration.restore()

        XCTAssertTrue(app.collectionDownloads.canRemoveDownload?(.playlist("favorites")) == true)
        XCTAssertEqual(app.collectionDownloads.downloadedState?(.playlist("favorites")), true)

        XCTAssertTrue(app.collectionDownloads.remove?(.playlist("favorites")) == true)
        let pendingIDs = Set(app.downloads.pendingRemoval.map(\.id))
        XCTAssertEqual(pendingIDs, Set([path1, path2, path3]))

        // Removing from "已下载 -> 喜爱歌曲" must also include all currently liked downloaded songs.
        app.downloads.cancelRemoval()
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("favorites"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), Set([path1, path2, path3]))

        app.downloads.cancelRemoval()
        app.songLibrary.replaceOnline([fav2, fav3])
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("favorites"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), [path2, path3])

        // If a 4th song is liked but NOT downloaded yet, downloadedState and collectionState must both report incomplete
        // so the download button and menu become clickable again.
        let fav4 = LibrarySongItem(id: "netease:42:104", title: "NotDownloaded", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 4, artwork: .missing, isFavorite: true)
        app.songLibrary.replaceOnline([fav1, fav2, fav3, fav4])
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(app.collectionDownloads.downloadedState?(.playlist("favorites")), false)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.isComplete, false)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.totalCount, 4)
        XCTAssertEqual(app.downloads.collectionState(of: .playlist("favorites"))?.completedCount, 3)
        XCTAssertTrue(app.collectionDownloads.canRemoveDownload?(.playlist("favorites")) == true)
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
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let app = AppContainer()
        let integration = DownloadMusicIntegration(account: account, container: app)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let playlistID = "netease-playlist:42:888"
        let route = LibraryRoute.playlist(playlistID)
        let item = LibraryPlaylistItem(id: playlistID, title: "My Online Playlist", artwork: .playlist, sourceOwnerID: "42")
        let s1 = song("netease:42:201", title: "Track1")
        let s2 = song("netease:42:202", title: "Track2")
        let s3 = song("netease:42:203", title: "NewTrack3")
        app.songLibrary.replace([song(path1, title: "Track1"), song(path2, title: "Track2")])
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s1, s2]], ownerID: "42")
        await integration.restore()

        XCTAssertEqual(app.downloads.collectionState(of: route)?.isComplete, true)
        XCTAssertEqual(app.collectionDownloads.downloadedState?(route), true)

        // Add a 3rd un-downloaded song to the online playlist.
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s1, s2, s3]], ownerID: "42")
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(app.downloads.collectionState(of: route)?.isComplete, false)
        XCTAssertEqual(app.downloads.collectionState(of: route)?.totalCount, 3)
        XCTAssertEqual(app.downloads.collectionState(of: route)?.completedCount, 2)
        XCTAssertEqual(app.collectionDownloads.downloadedState?(route), false)
        XCTAssertTrue(app.collectionDownloads.canDownload?(route) == true)
        XCTAssertTrue(app.collectionDownloads.canRemoveDownload?(route) == true)
        // The original snapshot is [201, 202]. The live list has dropped 201.
        let s4 = song("netease:42:204", title: "AddedLater")
        app.playlistLibrary.replaceOnlinePlaylists(items: [item], songs: [playlistID: [s2, s3, s4]], ownerID: "42")
        XCTAssertTrue(app.collectionDownloads.remove?(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), [path2, path4])
        app.downloads.cancelRemoval()

        app.playlistLibrary.setOnlineHasMore(playlistID, true, totalCount: 5)
        XCTAssertTrue(app.collectionDownloads.remove?(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), [path1, path2, path4])
        app.downloads.cancelRemoval()

        app.playlistLibrary.setOnlineHasMore(playlistID, false, totalCount: 0)
        app.playlistLibrary.updateOnlineSongs(playlistID: playlistID, songs: [], error: nil, loading: false)
        app.playlistLibrary.setPlaylistDetailReceived(true, for: playlistID)
        XCTAssertFalse(app.collectionDownloads.canRemoveDownload?(route) == true)
        app.downloadedMenuActions.removeDownload(.downloadedPlaylist("downloaded:playlist:888"))
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), [path1, path2])
        app.downloads.cancelRemoval()

        app.playlistLibrary.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        XCTAssertTrue(app.collectionDownloads.remove?(route) == true)
        XCTAssertEqual(Set(app.downloads.pendingRemoval.map(\.id)), [path1, path2])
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
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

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

    func testRemovingDownloadClearsDeletedLocalFileFromRuntimeSoFavoritesNeverPlaysMissingFile() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)
        let rel = "网易云/Album [1]/Removed [401].flac"
        let file = music.appending(path: rel)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio-401".utf8).write(to: file)

        let cachedTrack = LocalTrack(id: rel, title: "Removed", artist: "Artist", album: "Album", albumArtist: "Artist",
                                     trackNumber: 1, duration: 180, artworkData: nil, addedDate: Date())
        try JSONEncoder().encode([cachedTrack]).write(to: localStore.appending(path: "tracks.json"))

        let record = NeteaseDownloadRecord(
            metadata: .init(
                song: .init(id: 401, title: "Removed", artist: "Artist", album: "Album", artworkURL: nil, duration: 180, albumID: 1),
                albumArtist: "Artist", trackNumber: 1, discNumber: 1
            ),
            relativePath: rel, lyricsRelativePath: nil, quality: .lossless,
            downloadedAt: Date(), ownerID: 42
        )
        try AtomicJSONStore.write(DownloadIndex(records: [record]), to: downloadStore.appending(path: "index.json"))

        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let app = AppContainer()
        let runtime = LocalLibraryRuntime(
            documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player,
            favoriteAlbums: app.favoriteAlbums, pinnedAlbums: app.pinnedAlbums,
            deletedAlbums: app.deletedAlbums, onLocalSongsApplied: app.downloads.setLocalSongs
        )
        await runtime.restoreCachedState()
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let onlineFav = LibrarySongItem(id: "netease:42:401", title: "Removed", artist: "Artist", album: "Album",
                                        albumArtist: "Artist", trackNumber: 1, artwork: .missing, isFavorite: true)
        app.songLibrary.replaceOnline([onlineFav])
        await integration.restore()
        XCTAssertNotNil(app.songLibrary.localSong(id: rel))

        try await store.remove(songIDs: [401])
        await integration.finishPendingMetadataPublication()
        for _ in 0..<20 {
            if app.songLibrary.localSong(id: rel) == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertNil(app.songLibrary.localSong(id: rel), "Deleted downloaded file must be purged from local songs")
        XCTAssertEqual(app.favorites.map(\.id), ["netease:42:401"], "Favorites must revert to online song identity")
        withExtendedLifetime(integration) {}
    }

    func testRemovingDownloadNeverProducesDuplicateOrReflowingFavoritesDuringPersistence() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)

        func makeDownloadedTrack(id: Int64, title: String) throws -> (NeteaseDownloadRecord, LocalTrack, String) {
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
            let track = LocalTrack(id: rel, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
                                   trackNumber: Int(id), duration: 180, artworkData: nil, addedDate: Date())
            return (record, track, rel)
        }

        let (rec1, local1, path1) = try makeDownloadedTrack(id: 501, title: "First")
        let (rec2, local2, path2) = try makeDownloadedTrack(id: 502, title: "Second")
        try JSONEncoder().encode([local1, local2]).write(to: localStore.appending(path: "tracks.json"))
        try AtomicJSONStore.write(DownloadIndex(records: [rec1, rec2]), to: downloadStore.appending(path: "index.json"))

        @MainActor final class PersistCapture {
            var captureOnNextWrite = false
            var app: AppContainer?
            var favoritesDuringPersists: [[String]] = []
            var allSongsDuringPersists: [[String]] = []
            var firstStateIsNilDuringLastPersist: Bool?
            var firstLocalIsNilDuringLastPersist: Bool?
            var secondLocalFavoriteWhenFirstPurged: Bool?
            var asyncSnapshots: [[String]] = []
            var syncSnapshots: [[String]] = []
            var stopObserving = false

            func observeFavorites() {
                guard !stopObserving, let app else { return }
                let current = withObservationTracking {
                    app.favorites.map(\.id)
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.stopObserving, let app = self.app else { return }
                        self.syncSnapshots.append(app.favorites.map(\.id))
                    }
                    Task { @MainActor [weak self] in self?.observeFavorites() }
                }
                if asyncSnapshots.last != current { asyncSnapshots.append(current) }
            }

            func observeLocalSongs(_ path1: String, _ path2: String) {
                guard !stopObserving, let app else { return }
                _ = withObservationTracking {
                    app.songLibrary.songs.count
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.stopObserving, let app = self.app else { return }
                        if self.secondLocalFavoriteWhenFirstPurged == nil,
                           app.songLibrary.localSong(id: path1) == nil {
                            self.secondLocalFavoriteWhenFirstPurged = app.songLibrary.localSong(id: path2)?.isFavorite
                        }
                        self.syncSnapshots.append(app.favorites.map(\.id))
                    }
                    Task { @MainActor [weak self] in self?.observeLocalSongs(path1, path2) }
                }
            }

            func observeStoreRecords(_ store: NeteaseDownloadStore) {
                guard !stopObserving else { return }
                _ = withObservationTracking {
                    store.records.count
                } onChange: { [weak self, weak store] in
                    MainActor.assumeIsolated {
                        guard let self, !self.stopObserving, let app = self.app else { return }
                        self.syncSnapshots.append(app.favorites.map(\.id))
                    }
                    Task { @MainActor [weak self, weak store] in
                        guard let self, let store else { return }
                        self.observeStoreRecords(store)
                    }
                }
            }
        }
        let capture = PersistCapture()

        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(
            directory: downloadStore,
            musicDirectory: music,
            transport: transport,
            writeIndex: { data, url in
                try await NeteaseDownloadStore.writeIndexFile(data, url)
                await MainActor.run {
                    guard capture.captureOnNextWrite, let app = capture.app else { return }
                    capture.favoritesDuringPersists.append(app.favorites.map(\.id))
                    capture.allSongsDuringPersists.append(app.allSongs.map(\.id))
                    capture.firstStateIsNilDuringLastPersist = app.downloads.state(of: "netease:42:501") == nil
                    capture.firstLocalIsNilDuringLastPersist = app.songLibrary.localSong(id: path1) == nil
                }
            }
        )
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let app = AppContainer()
        capture.app = app
        let runtime = LocalLibraryRuntime(
            documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player,
            favoriteAlbums: app.favoriteAlbums, pinnedAlbums: app.pinnedAlbums,
            deletedAlbums: app.deletedAlbums, onLocalSongsApplied: app.downloads.setLocalSongs
        )
        await runtime.restoreCachedState()
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let now = Date()
        let fav1 = LibrarySongItem(id: "netease:42:501", title: "First", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing,
                                   isFavorite: true, favoriteAddedAt: now.addingTimeInterval(3))
        let fav2 = LibrarySongItem(id: "netease:42:502", title: "Second", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 2, artwork: .missing,
                                   isFavorite: true, favoriteAddedAt: now.addingTimeInterval(2))
        let fav3 = LibrarySongItem(id: "netease:42:503", title: "Third", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 3, artwork: .missing,
                                   isFavorite: true, favoriteAddedAt: now.addingTimeInterval(1))
        app.songLibrary.replaceOnline([fav1, fav2, fav3])
        // Simulate favorite projection having been overlaid onto the local downloaded copies.
        await integration.restore()
        var localFav1 = try XCTUnwrap(app.songLibrary.localSong(id: path1))
        localFav1.isFavorite = true
        localFav1.favoriteAddedAt = fav1.favoriteAddedAt
        var localFav2 = try XCTUnwrap(app.songLibrary.localSong(id: path2))
        localFav2.isFavorite = true
        localFav2.favoriteAddedAt = fav2.favoriteAddedAt
        app.songLibrary.updateLocalMetadata([path1: localFav1, path2: localFav2])
        // Simulate the removed track currently being loaded in the active playback queue.
        app.player.play([localFav1, fav2, fav3], startingAt: 0, from: "喜爱歌曲")

        let expectedFavorites = ["netease:42:501", "netease:42:502", "netease:42:503"]
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites)
        XCTAssertEqual(app.downloads.state(of: "netease:42:501"), .downloaded)

        // Track both synchronous mutation edges (records/favorites/localSongs) and async observation ticks.
        capture.observeFavorites()
        capture.observeStoreRecords(store)
        capture.observeLocalSongs(path1, path2)

        capture.captureOnNextWrite = true
        try await store.remove(songIDs: [501])
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites, "Favorites must remain identical right after remove")
        XCTAssertNil(app.songLibrary.localSong(id: path1), "Removed download file must be purged immediately")
        XCTAssertFalse(app.downloads.isDownloadedSong(path1))
        XCTAssertNil(app.downloads.state(of: "netease:42:501"))
        XCTAssertEqual(app.downloads.state(of: "netease:42:502"), .downloaded)
        XCTAssertEqual(app.player.current.id, "netease:42:501", "Active player song must remap cleanly to online ID")

        await integration.finishPendingMetadataPublication()
        await Task.yield()
        capture.stopObserving = true

        XCTAssertFalse(capture.favoritesDuringPersists.isEmpty)
        for favoritesDuringPersist in capture.favoritesDuringPersists {
            XCTAssertEqual(favoritesDuringPersist, expectedFavorites,
                           "Favorites must never duplicate the removed song during any index persistence pass")
        }
        XCTAssertEqual(capture.allSongsDuringPersists.last?.filter { $0 == path1 || $0 == "netease:42:501" }, ["netease:42:501"],
                       "Catalog must transition atomically without showing both local and online rows")
        XCTAssertEqual(capture.firstStateIsNilDuringLastPersist, true)
        XCTAssertEqual(capture.firstLocalIsNilDuringLastPersist, true)
        XCTAssertEqual(capture.secondLocalFavoriteWhenFirstPurged, true,
                       "Purging one removed download must not clobber unrelated downloaded songs' projected metadata")
        XCTAssertEqual(capture.asyncSnapshots, [expectedFavorites], "Favorites row identities must never churn or duplicate")
        for syncSnapshot in capture.syncSnapshots {
            XCTAssertEqual(syncSnapshot, expectedFavorites,
                           "Favorites must remain duplicate-free even on synchronous mutation edges before purge finishes")
        }
        let persistedTracks = try await LocalLibraryTrackCache().read(from: localStore.appending(path: "tracks.sqlite"))
        XCTAssertEqual(persistedTracks?.map(\.id), [path2], "SQLite track index must still persist the deletion")
        withExtendedLifetime(integration) {}
    }

    private actor WriteGate {
        private var armed = false
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var didEnter = false

        func arm() { armed = true }

        func waitUntilWriteStarts() async {
            if didEnter { return }
            await withCheckedContinuation { enteredContinuation = $0 }
        }

        func pauseIfArmed() async {
            guard armed else { return }
            armed = false
            didEnter = true
            enteredContinuation?.resume()
            enteredContinuation = nil
            await withCheckedContinuation { releaseContinuation = $0 }
        }

        func release() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }
    }

    func testImmediateReimportAtPurgedPathNeverPublishesOldMetadata() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let path = "网易云/replaced.flac"
        let file = music.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: file)
        let replacement = try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac")
        let old = LocalTrack(id: path, title: "Old title", artist: "Artist", album: "Album", albumArtist: "Artist",
                             trackNumber: 1, duration: 1, artworkData: nil, addedDate: Date())
        try JSONEncoder().encode([old]).write(to: root.appending(path: "tracks.json"))
        let app = AppContainer(documents: root, store: root)
        let gate = WriteGate()
        var published: [String] = []
        let runtime = LocalLibraryRuntime(
            documents: root, store: root, songLibrary: app.songLibrary, playlistLibrary: app.playlistLibrary,
            player: app.player, favoriteAlbums: app.favoriteAlbums, pinnedAlbums: app.pinnedAlbums,
            deletedAlbums: app.deletedAlbums, beforeCacheWrite: { await gate.pauseIfArmed() },
            onLocalSongsApplied: { songs in published.append(contentsOf: songs.map(\.title)) }
        )
        await runtime.restoreCachedState()
        XCTAssertEqual(app.songLibrary.localSong(id: path)?.title, old.title)
        await gate.arm()
        let stale = Task { await runtime.removeMissingFiles(["missing.flac"]) }
        await gate.waitUntilWriteStarts()
        try FileManager.default.removeItem(at: file)
        runtime.purgeRemovedFiles([path])
        published.removeAll()
        try replacement.write(to: file)
        await runtime.importFile(path)
        await gate.release()
        await stale.value
        let index = root.appending(path: "tracks.sqlite")
        let immediate = try await LocalLibraryTrackCache().read(from: index)
        XCTAssertFalse(immediate?.contains { $0.title == old.title } == true)
        for _ in 0..<250 {
            if !runtime.isScanning, app.songLibrary.localSong(id: path) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(runtime.status)
        XCTAssertFalse(published.contains(old.title))
        XCTAssertEqual(app.songLibrary.localSong(id: path)?.title, "测试曲目")
        let saved = try await LocalLibraryTrackCache().read(from: index)
        XCTAssertEqual(saved?.map(\.id), [path])
        XCTAssertEqual(saved?.first?.title, "测试曲目")
    }

    func testInFlightImportWriteNeverResurrectsPurgedDownloadInFavorites() async throws {
        struct DownloadIndex: Encodable {
            let records: [NeteaseDownloadRecord]
            let collections: [NeteaseDownloadCollection] = []
            let jobs: [NeteaseDownloadJob] = []
        }

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let music = try LocalMusicScanner.prepareDirectory(documents: root)
        let localStore = root.appending(path: "Local State")
        try FileManager.default.createDirectory(at: localStore, withIntermediateDirectories: true)
        let downloadStore = root.appending(path: "Download State")
        try FileManager.default.createDirectory(at: downloadStore, withIntermediateDirectories: true)

        func makeDownloadedTrack(id: Int64, title: String) throws -> (NeteaseDownloadRecord, LocalTrack, String) {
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
            let track = LocalTrack(id: rel, title: title, artist: "Artist", album: "Album", albumArtist: "Artist",
                                   trackNumber: Int(id), duration: 180, artworkData: nil, addedDate: Date())
            return (record, track, rel)
        }

        let (rec1, local1, path1) = try makeDownloadedTrack(id: 601, title: "First")
        let (rec2, local2, path2) = try makeDownloadedTrack(id: 602, title: "Second")
        try JSONEncoder().encode([local1, local2]).write(to: localStore.appending(path: "tracks.json"))
        try AtomicJSONStore.write(DownloadIndex(records: [rec1, rec2]), to: downloadStore.appending(path: "index.json"))

        let defaultsSuite = "DownloadedLibraryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        defaults.set([path1, path2], forKey: AppDefaultsKey.favoriteSongs)

        let gate = WriteGate()
        let transport = NeteaseDownloadTransport(spool: downloadStore.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: downloadStore, musicDirectory: music, transport: transport)
        let account = NeteaseAccount(
            readSession: { nil }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw NeteaseAccountError.authenticationRequired },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )
        let app = AppContainer(albumDefaults: defaults, documents: root, store: localStore)
        let runtime = LocalLibraryRuntime(
            documents: root, store: localStore, songLibrary: app.songLibrary,
            playlistLibrary: app.playlistLibrary, player: app.player,
            favoriteAlbums: app.favoriteAlbums, pinnedAlbums: app.pinnedAlbums,
            deletedAlbums: app.deletedAlbums, defaults: defaults,
            beforeCacheWrite: { await gate.pauseIfArmed() },
            onLocalSongsApplied: app.downloads.setLocalSongs
        )
        await runtime.restoreCachedState()
        let integration = DownloadMusicIntegration(account: account, container: app, runtime: runtime)
        var bridge = OnlineBridge()
        integration.connect(into: &bridge)
        app.installOnlineBridge(bridge)

        let now = Date()
        let fav1 = LibrarySongItem(id: "netease:42:601", title: "First", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing,
                                   isFavorite: true, favoriteAddedAt: now.addingTimeInterval(2))
        let fav2 = LibrarySongItem(id: "netease:42:602", title: "Second", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 2, artwork: .missing,
                                   isFavorite: true, favoriteAddedAt: now.addingTimeInterval(1))
        app.songLibrary.replaceOnline([fav1, fav2])
        await integration.restore()

        let expectedFavorites = ["netease:42:601", "netease:42:602"]
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites)

        // Start an unrelated import/cleanup pass whose merged track list still contains `path1`,
        // pause it right before SQLite write, then remove download 601 while that write is in flight.
        await gate.arm()
        let inFlightImport = Task { await runtime.removeMissingFiles(["网易云/Album [1]/NonExistent [999].flac"]) }
        await gate.waitUntilWriteStarts()

        try await store.remove(songIDs: [601])
        XCTAssertNil(app.songLibrary.localSong(id: path1))
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites)

        // Resume the stale in-flight write: it must NOT resurrect `path1` in memory or favorites.
        await gate.release()
        await inFlightImport.value
        XCTAssertNil(app.songLibrary.localSong(id: path1), "Stale in-flight cache write must never resurrect purged download")
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites)

        // Allow the follow-up drain + metadata pass to persist the removal cleanly into SQLite.
        await integration.finishPendingMetadataPublication()
        for _ in 0..<20 {
            if !runtime.isScanning {
                let tracks = try await LocalLibraryTrackCache().read(from: localStore.appending(path: "tracks.sqlite"))
                if tracks?.map(\.id) == [path2] { break }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let finalTracks = try await LocalLibraryTrackCache().read(from: localStore.appending(path: "tracks.sqlite"))
        XCTAssertEqual(finalTracks?.map(\.id), [path2], "Follow-up drain must remove the purged track from SQLite")
        XCTAssertNil(app.songLibrary.localSong(id: path1))
        XCTAssertEqual(app.favorites.map(\.id), expectedFavorites)
        withExtendedLifetime(integration) {}
    }
}
