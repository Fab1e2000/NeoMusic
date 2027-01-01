import FrontAMCore
import Observation
import Synchronization
import XCTest
@testable import FrontAMPages
@testable import NeoMusic

@MainActor
final class PlaylistLibraryTests: XCTestCase {
    func testSidebarArtworkRecoversAfterOfflineMissAndReusesBadge() async throws {
        let store = SidebarPlaylistArtworkStore()
        let id = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(id + ".png")
        try XCTUnwrap(PlayerTestFixtures.artwork().pngData()).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let playlist = AppTabPlaylist(id: "one", title: "One", artwork: .deferred(id: id, placeholder: .playlist))
        var attempts = 0
        let action = ArtworkLoadAction(resolve: { _ in
            attempts += 1
            return attempts == 1 ? nil : file
        })
        await store.loadMissing(for: [playlist], loadArtwork: action, displayScale: 2, isOffline: true, retryDelay: .zero)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(store.revision, 0)

        for _ in 0..<2 {
            await store.loadMissing(for: [playlist], loadArtwork: action, displayScale: 2, isOffline: false, retryDelay: .zero)
        }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(store.revision, 1)
    }

    func testSidebarArtworkRetriesSharedFailureOnlyOncePerLoad() async {
        let store = SidebarPlaylistArtworkStore()
        let artwork = Artwork.deferred(id: UUID().uuidString, placeholder: .playlist)
        let playlists = ["one", "two"].map { AppTabPlaylist(id: $0, title: $0, artwork: artwork) }
        var attempts = 0
        let action = ArtworkLoadAction(resolve: { _ in attempts += 1; return nil })
        await store.loadMissing(for: playlists, loadArtwork: action, displayScale: 2, isOffline: false, retryDelay: .zero)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(store.revision, 0)
    }

    private func library() -> PlaylistLibrary {
        PlaylistLibrary(playlists: [
            LibraryPlaylistItem(id: "one", title: "one", artwork: .playlist),
            LibraryPlaylistItem(id: "two", title: "two", artwork: .playlist),
            LibraryPlaylistItem(id: "favorites", title: "喜爱歌曲", artwork: .favorites, isSystem: true),
        ])
    }

    private func song(_ id: String, title: String? = nil) -> LibrarySongItem {
        LibrarySongItem(id: id, title: title ?? id, artist: "艺人", album: "专辑", albumArtist: "艺人",
                        trackNumber: 1, artwork: .missing)
    }

    func testLoadedCollectionMatchesSharedCoversInOrderAndReplacesOldIndex() throws {
        let a = try XCTUnwrap(URL(string: "https://example.org/a"))
        let b = try XCTUnwrap(URL(string: "https://example.org/b"))
        let c = try XCTUnwrap(URL(string: "https://example.org/c"))
        let item = LibraryPlaylistItem(id: "one", title: "One", artwork: .playlist)
        func track(_ id: Int64, _ cover: URL?) -> NeteaseMusicSong {
            NeteaseMusicSong(id: id, title: "Song", artist: "Artist", album: "Album", artworkURL: cover, duration: 120)
        }
        var collection = HomeMusicIntegration.LoadedCollection(
            item: item, songs: [track(1, a), track(2, b), track(3, nil), track(1, a), track(4, a), track(5, c)])
        var matches: [Int64] = []
        collection.forEachSong(matching: [b, a]) { matches.append($0.id) }
        XCTAssertEqual(matches, [1, 2, 1, 4])
        collection = .init(item: item, songs: [track(6, c)])
        matches.removeAll()
        collection.forEachSong(matching: [a, b]) { matches.append($0.id) }
        XCTAssertTrue(matches.isEmpty)
        collection.forEachSong(matching: [c]) { matches.append($0.id) }
        XCTAssertEqual(matches, [6])
    }

    func testPlaylistLookupTracksReorderEditsAndDownloadedFallback() {
        let first = LibraryPlaylistItem(id: "same", title: "First", artwork: .playlist)
        let second = LibraryPlaylistItem(id: "same", title: "Second", artwork: .playlist)
        let other = LibraryPlaylistItem(id: "other", title: "Other", artwork: .playlist)
        let downloaded = LibraryPlaylistItem(id: "same", title: "Downloaded", artwork: .playlist,
                                             isDownloadedSnapshot: true)
        let library = PlaylistLibrary(playlists: [first, other, second])
        library.downloadedSnapshotItems = [downloaded]
        XCTAssertEqual(library.playlist("same"), first)

        let primaryChanges = Mutex(0)
        withObservationTracking {
            XCTAssertEqual(library.playlist("same"), first)
        } onChange: { primaryChanges.withLock { $0 += 1 } }
        library.downloadedSnapshotItems = []
        XCTAssertEqual(primaryChanges.withLock { $0 }, 0)
        library.playlists.swapAt(0, 1)
        XCTAssertEqual(primaryChanges.withLock { $0 }, 1)
        XCTAssertEqual(library.playlist("same"), first)
        library.playlists.swapAt(1, 2)
        XCTAssertEqual(library.playlist("same"), second)
        library.playlists[1].title = "Edited"
        XCTAssertEqual(library.playlist("same")?.title, "Edited")

        library.playlists = [other]
        let fallbackChanges = Mutex(0)
        withObservationTracking {
            XCTAssertNil(library.playlist("same"))
        } onChange: { fallbackChanges.withLock { $0 += 1 } }
        library.downloadedSnapshotItems = [downloaded]
        XCTAssertEqual(fallbackChanges.withLock { $0 }, 1)
        XCTAssertEqual(library.playlist("same"), downloaded)
    }

    func testCollectedPlaylistDeletionAsksTheAccountAndCanThenDropTheCard() {
        var item = LibraryPlaylistItem(id: "netease-playlist:1:9", title: "Collected", artwork: .playlist, sourceOwnerID: "1")
        item.isSubscribed = true
        let page = PlaylistLibrary(playlists: [])
        page.replaceOnlinePlaylists(items: [item], songs: [:], ownerID: "1")
        var requested: String?
        page.configureOnlineService(StubPlaylistOnlineService(unsubscribe: { requested = $0 }))
        XCTAssertTrue(page.canUnsubscribe(item.id))
        XCTAssertFalse(page.canDelete(item.id))
        page.deletePlaylist(item.id)
        XCTAssertEqual(requested, item.id)
        XCTAssertNotNil(page.playlist(item.id))
        page.releaseRetainedOnlinePlaylist(item.id)
        XCTAssertNil(page.playlist(item.id))
        page.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        XCTAssertNil(page.playlist(item.id))
    }

    func testLegacyRetainedUnsubscribedPlaylistIsIgnoredWhenSyncingOnlinePlaylists() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let prefsURL = root.appendingPathComponent("online-playlist-preferences-1.json")
        let legacy: [String: PlaylistLibrary.OnlinePreference] = [
            "netease-playlist:1:77": .init(
                favorite: true,
                pinned: false,
                folder: nil,
                firstSeen: Date(),
                lastPlayed: nil,
                retained: .init(title: "Ghost", subtitle: "Home", artworkFile: nil, songIDs: [])
            )
        ]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try AtomicJSONStore.write(legacy, to: prefsURL)

        let page = PlaylistLibrary(playlists: [])
        XCTAssertTrue(page.configurePersistence(url: url, songs: []))
        page.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        XCTAssertNil(page.playlist("netease-playlist:1:77"))
    }

    func testMixedPlaylistRestoresSavedOnlineMetadataOnlyAfterMatchingIdentity() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let cover = root.appendingPathComponent("cover.image")
        let local = song("local.mp3")
        let online = LibrarySongItem(id: "netease:42:7", title: "Saved title", artist: "Saved artist", album: "Album", albumArtist: "Saved artist", trackNumber: 1,
                                    artwork: .file(cover), artworkData: Data([1, 2, 3]), artworkURL: cover, duration: 240, onlineAlbumID: 9,
                                    artistReferences: [.init(id: "catalog:artist:3", name: "Saved artist")])
        let original = library()
        XCTAssertTrue(original.configurePersistence(url: url, songs: [local]))
        original.restoreOnlineIdentity(ownerID: "42")
        original.addSongs([online, local], to: "one")
        await original.flushPersistence()

        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [local]))
        XCTAssertEqual(restored.songs(in: "one").map(\.id), [online.id, local.id])
        XCTAssertEqual(restored.songs(in: "one").first, .unavailable(online.id))
        XCTAssertEqual(restored.songs(in: "one").last, local)
        restored.restoreOnlineIdentity(ownerID: "42")
        let visible = try XCTUnwrap(restored.songs(in: "one").first)
        XCTAssertEqual(visible.title, online.title)
        XCTAssertEqual(visible.artistReferences, online.artistReferences)
        XCTAssertEqual(visible.onlineAlbumID, online.onlineAlbumID)
        XCTAssertEqual(visible.duration, 240)
        XCTAssertEqual(visible.artwork, .file(cover))
        XCTAssertNil(visible.artworkData)

        restored.restoreOnlineIdentity(ownerID: "43")
        XCTAssertEqual(restored.songs(in: "one").first, .unavailable(online.id))
        restored.reconcileOnlineSongs([online])
        restored.updateArtwork(songs: [online.id: online])
        XCTAssertEqual(restored.songs(in: "one").first, .unavailable(online.id))
        restored.renamePlaylist("one", to: "Edited while another account is active")
        await restored.flushPersistence()

        let reopened = PlaylistLibrary(playlists: [])
        XCTAssertTrue(reopened.configurePersistence(url: url, songs: [local]))
        reopened.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(reopened.songs(in: "one").first?.title, online.title)
        reopened.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        await reopened.flushPersistence()
        XCTAssertEqual(reopened.songs(in: "one").first, .unavailable(online.id))
        XCTAssertEqual(reopened.songs(in: "one").last, local)
        reopened.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(reopened.songs(in: "one").first?.title, online.title)
    }

    func testMixedPlaylistSnapshotIncludesOnlyReferencedOnlineSongsAndFileArtwork() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let library = library()
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        let remote = URL(string: "https://fixture.test/temporary-cover")!
        let selected = LibrarySongItem(id: "netease:42:7", title: "Selected", artist: "Artist", album: "Album", albumArtist: "Artist", trackNumber: 1,
                                       artwork: .missing, artworkData: Data([1, 2, 3]), artworkURL: remote)
        let unrelated = song("netease:42:8")
        let external = LibraryPlaylistItem(id: "netease-playlist:42:1", title: "External", artwork: .playlist, sourceOwnerID: "42")
        library.replaceOnlinePlaylists(items: [external], songs: [external.id: [selected, unrelated]], ownerID: "42")
        await library.flushPersistence()
        library.addSongs([selected, song("local.mp3")], to: "one")
        await library.flushPersistence()

        let snapshot = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertEqual(Set(snapshot.onlineSongs?.keys.map { $0 } ?? []), [selected.id])
        XCTAssertNil(snapshot.onlineSongs?[selected.id]?.artworkURL)
        XCTAssertFalse(snapshot.playlists.contains { $0.id == external.id })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let metadata = try XCTUnwrap(object["onlineSongs"] as? [String: [String: Any]])
        XCTAssertNil(metadata[selected.id]?["artworkData"])

        library.removeSong(selected.id, from: "one")
        await library.flushPersistence()
        let removed = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        XCTAssertTrue(removed.onlineSongs?.isEmpty == true)
        XCTAssertEqual(library.songs(in: external.id).count, 2)
    }

    func testMixedPlaylistPersistsLaterOnlineMetadataAndArtworkWithoutCatalogRestore() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let library = library()
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        library.restoreOnlineIdentity(ownerID: "42")
        library.addSongs([song("netease:42:7")], to: "one")
        await library.flushPersistence()
        let initialBytes = try Data(contentsOf: url)
        let updated = LibrarySongItem(id: "netease:42:7", title: "Updated", artist: "New artist", album: "Album", albumArtist: "New artist", trackNumber: 1, artwork: .missing)
        library.reconcileOnlineSongs([updated])
        let cover = root.appendingPathComponent("later-cover.image")
        var artwork = updated
        artwork.artwork = .file(cover)
        artwork.artworkURL = cover
        library.updateArtwork(songs: [artwork.id: artwork])
        library.restoreOnlineIdentity(ownerID: nil)
        XCTAssertEqual(library.songs(in: "one").first, .unavailable(artwork.id))
        XCTAssertEqual(try Data(contentsOf: url), initialBytes)
        library.persistRestoredMetadata()
        await library.flushPersistence()

        let restored = PlaylistLibrary(playlists: [])
        restored.restoreOnlineIdentity(ownerID: "42")
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        XCTAssertEqual(restored.songs(in: "one").first?.title, "Updated")
        XCTAssertEqual(restored.songs(in: "one").first?.artist, "New artist")
        XCTAssertEqual(restored.songs(in: "one").first?.artwork, .file(cover))
        restored.reconcileSongs([])
        await restored.flushPersistence()
        XCTAssertEqual(restored.songs(in: "one").first?.title, "Updated")
    }

    func testLegacyMixedPlaylistWithoutMetadataKeepsReferencesAndAcceptsCurrentOwnerRefresh() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let original = library()
        XCTAssertTrue(original.configurePersistence(url: url, songs: []))
        original.addSongs([song("netease:42:7")], to: "one")
        await original.flushPersistence()
        var legacy = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: Data(contentsOf: url))
        legacy.onlineSongs = nil
        let data = try JSONEncoder().encode(legacy)
        let decoded = try JSONDecoder().decode(PlaylistLibrary.Snapshot.self, from: data)
        XCTAssertNil(decoded.onlineSongs)

        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [], restoredState: .success(decoded)))
        restored.restoreOnlineIdentity(ownerID: "42")
        XCTAssertEqual(restored.songs(in: "one").map(\.id), ["netease:42:7"])
        XCTAssertEqual(restored.songs(in: "one").first, .unavailable("netease:42:7"))
        let refreshed = song("netease:42:7")
        restored.reconcileOnlineSongs([refreshed])
        XCTAssertEqual(restored.songs(in: "one").first?.title, refreshed.title)
    }

    func testPlaylistDetailProjectionUpdatesControlsAndDataWithoutRepeatingWork() {
        let first = LibrarySongItem(id: "a", title: "Alpha", artist: "Zed", album: "Record two",
                                   albumArtist: "Zed", trackNumber: 1, artwork: .missing, duration: 125)
        let second = LibrarySongItem(id: "b", title: "Beta", artist: "Ada", album: "Record one",
                                    albumArtist: "Ada", trackNumber: 2, artwork: .missing, duration: 65)
        let projection = LibraryListProjection<TrackFilterProjectionInput, TrackFilterProjectionResult>()
        var calculations = 0
        func result(_ input: TrackFilterProjectionInput) -> TrackFilterProjectionResult {
            projection.value(for: input) { calculations += 1; return input.calculate() }
        }
        let input = TrackFilterProjectionInput(tracks: [second, first], query: "", sort: .order)
        XCTAssertEqual(result(input).tracks.map(\.id), ["b", "a"])
        XCTAssertEqual(result(input).totalDuration, 190)
        XCTAssertEqual(calculations, 1)
        XCTAssertEqual(result(.init(tracks: input.tracks, query: "", sort: .title)).tracks.map(\.id), ["a", "b"])
        XCTAssertEqual(result(.init(tracks: input.tracks, query: "", sort: .artist)).tracks.map(\.id), ["b", "a"])
        XCTAssertEqual(result(.init(tracks: input.tracks, query: "Record one", sort: .album)).tracks.map(\.id), ["b"])
        XCTAssertEqual(result(.init(tracks: input.tracks, query: "zed", sort: .order)).tracks.map(\.id), ["a"])
        let changed = result(.init(tracks: [second], query: "", sort: .order))
        XCTAssertEqual(changed.tracks.map(\.id), ["b"])
        XCTAssertEqual(changed.totalDuration, 65)
        XCTAssertEqual(calculations, 6)
    }

    func testCancelFavoriteKeepsSongInLibraryAndCanBeRestored() {
        var favorite = song("a")
        favorite.isFavorite = true
        let library = SongLibrary(songs: [favorite, song("b")])
        library.setFavorite("a", false)
        library.setFavorite("a", false)
        library.setFavorite("missing", false)
        XCTAssertEqual(library.songs.map(\.id), ["a", "b"])
        XCTAssertTrue(library.songs.filter(\.isFavorite).isEmpty)
        library.toggleFavorite("a")
        XCTAssertEqual(library.songs.filter(\.isFavorite).map(\.id), ["a"])
    }

    func testSavePlaylistCommitsDraftAndRejectsEmptyOrSystemTarget() {
        let library = library()
        library.addSongs([song("a")], to: "one")
        library.savePlaylist("one", title: " changed ", description: "说明", showsOnProfile: false,
                             artwork: .playlist, songs: [song("b"), song("b")])
        XCTAssertEqual(library.playlist("one")?.title, "changed")
        XCTAssertEqual(library.playlist("one")?.description, "说明")
        XCTAssertEqual(library.playlist("one")?.showsOnProfile, false)
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b"])
        library.savePlaylist("one", title: " ", description: "wrong", showsOnProfile: true,
                             artwork: .playlist, songs: [])
        library.savePlaylist("favorites", title: "wrong", description: "", showsOnProfile: true,
                             artwork: .playlist, songs: [])
        XCTAssertEqual(library.playlist("one")?.description, "说明")
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b"])
        XCTAssertEqual(library.playlist("favorites")?.title, "喜爱歌曲")
    }

    func testDownloadedFavoritesSnapshotHidesWhileSignedInAndShowsWhenSignedOut() {
        let library = library()
        let snapshotID = PlaylistRouteIdentity.downloadedID(99)
        let snapshot = LibraryPlaylistItem(id: snapshotID, title: "喜欢的音乐", artwork: .playlist)

        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: "1")
        library.replaceDownloadedPlaylists(items: [snapshot], songs: [snapshotID: [song("a")]],
                                           onlineAliases: [snapshotID: "favorites"])
        XCTAssertFalse(library.playlists.contains { $0.id == snapshotID })

        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        XCTAssertTrue(library.playlists.contains { $0.id == snapshotID })
    }

    func testDownloadedPlaylistFolderPlacementSurvivesOnlineRefreshAndPersistenceReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")

        let downloadedID = PlaylistRouteIdentity.downloadedID(100)
        let onlineAliasID = PlaylistRouteIdentity.accountID(owner: "1", playlistID: 100)
        let otherOnlineID = PlaylistRouteIdentity.accountID(owner: "1", playlistID: 200)
        let downloaded = LibraryPlaylistItem(id: downloadedID, title: "离线歌单", artwork: .playlist)
        let aliasedOnline = LibraryPlaylistItem(id: onlineAliasID, title: "在线同名歌单", artwork: .playlist, sourceOwnerID: "1")
        let otherOnline = LibraryPlaylistItem(id: otherOnlineID, title: "其他在线歌单", artwork: .playlist, sourceOwnerID: "1")

        let library = library()
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        let folder = library.createFolder(named: "精选文件夹", in: nil)
        library.replaceDownloadedPlaylists(
            items: [downloaded],
            songs: [downloadedID: [song("a")]],
            onlineAliases: [downloadedID: onlineAliasID]
        )
        library.move(playlistID: downloadedID, to: folder.id)
        await library.flushPersistence()
        XCTAssertEqual(library.folderID(of: downloadedID), folder.id)

        // Refreshing unrelated online playlists must keep the downloaded playlist in its folder.
        library.replaceOnlinePlaylists(items: [otherOnline], songs: [otherOnlineID: []], ownerID: "1")
        XCTAssertTrue(library.playlists.contains { $0.id == downloadedID })
        XCTAssertEqual(library.folderID(of: downloadedID), folder.id)

        // When the online alias is present, the downloaded snapshot hides and must not retain a stale placement.
        library.replaceOnlinePlaylists(items: [aliasedOnline], songs: [onlineAliasID: []], ownerID: "1")
        XCTAssertFalse(library.playlists.contains { $0.id == downloadedID })
        XCTAssertNil(library.folderID(of: downloadedID))

        // Signing out makes the downloaded snapshot visible again and restores its saved folder placement.
        library.replaceOnlinePlaylists(items: [], songs: [:], ownerID: nil)
        XCTAssertTrue(library.playlists.contains { $0.id == downloadedID })
        XCTAssertEqual(library.folderID(of: downloadedID), folder.id)
        await library.flushPersistence()

        // Reloading from persistence + re-publishing downloaded and online playlists preserves the folder placement.
        let restored = PlaylistLibrary(playlists: [])
        XCTAssertTrue(restored.configurePersistence(url: url, songs: []))
        restored.replaceDownloadedPlaylists(
            items: [downloaded],
            songs: [downloadedID: [song("a")]],
            onlineAliases: [downloadedID: onlineAliasID]
        )
        restored.replaceOnlinePlaylists(items: [otherOnline], songs: [otherOnlineID: []], ownerID: "1")
        XCTAssertTrue(restored.playlists.contains { $0.id == downloadedID })
        XCTAssertEqual(restored.folderID(of: downloadedID), folder.id)
    }

    func testAddingASongRecordsWhenItJoinedAndRestoresThatTime() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let original = library()
        XCTAssertTrue(original.configurePersistence(url: url, songs: []))
        let before = Date()
        original.addSongs([song("a")], to: "one")
        await original.flushPersistence()
        original.addSongs([song("a")], to: "one")
        await original.flushPersistence()
        let added = try XCTUnwrap(original.recentlyAddedSongs()["a"]?.addedAt)
        XCTAssertGreaterThanOrEqual(added, before)
        let restored = library()
        XCTAssertTrue(restored.configurePersistence(url: url, songs: [song("a")]))
        XCTAssertEqual(restored.recentlyAddedSongs()["a"]?.addedAt, added)
        restored.removeSong("a", from: "one")
        await restored.flushPersistence()
        XCTAssertNil(restored.recentlyAddedSongs()["a"])
    }

    func testRecentSongProjectionTracksPlaylistOrderAndContentsAfterCacheHits() throws {
        let library = library()
        let first = song("a", title: "First copy")
        let last = song("a", title: "Last copy")
        library.addSongs([first], to: "one")
        library.addSongs([last], to: "two")
        library.contents["favorites"] = [song("a")]
        let addedAt = try XCTUnwrap(library.recentlyAddedSongs()["a"]?.addedAt)

        let changes = Mutex(0)
        withObservationTracking {
            XCTAssertEqual(library.recentlyAddedSongs()["a"]?.song.title, last.title)
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        library.playlists.swapAt(0, 1)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(library.recentlyAddedSongs()["a"]?.song.title, first.title)
        XCTAssertEqual(library.recentlyAddedSongs()["a"]?.addedAt, addedAt)

        withObservationTracking {
            XCTAssertEqual(library.recentlyAddedSongs()["a"]?.song.title, first.title)
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        library.contents["one"] = []
        XCTAssertEqual(changes.withLock { $0 }, 2)
        XCTAssertEqual(library.recentlyAddedSongs()["a"]?.song.title, last.title)
        let replacement = song("a", title: last.title)
        XCTAssertEqual(replacement, last)
        library.contents["two"] = [replacement]
        XCTAssertEqual(library.recentlyAddedSongs()["a"]?.song.artworkIdentity, replacement.artworkIdentity)
        library.contents["two"] = []
        XCTAssertTrue(library.recentlyAddedSongs().isEmpty)
    }

    func testAddDeduplicatesAndPreservesOrderWithoutChangingOtherPlaylist() {
        let library = library()
        library.addSongs([song("a")], to: "two")
        library.addSongs([song("b"), song("a"), song("b")], to: "one")
        library.addSongs([song("a"), song("c")], to: "one")
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b", "a", "c"])
        XCTAssertEqual(library.songs(in: "two").map(\.id), ["a"])
    }

    func testRemovingSongOnlyChangesItsPlaylist() {
        let library = library()
        for id in ["one", "two"] { library.addSongs([song("a"), song("b")], to: id) }
        library.removeSong("a", from: "one")
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b"])
        XCTAssertEqual(library.songs(in: "two").map(\.id), ["a", "b"])
    }

    func testInvalidTargetsAndSystemPlaylistCannotBeEdited() {
        let library = library()
        for id in ["missing", "favorites"] {
            library.addSongs([song("a")], to: id)
            library.renamePlaylist(id, to: "changed")
            library.deletePlaylist(id)
            XCTAssertTrue(library.songs(in: id).isEmpty)
        }
        XCTAssertEqual(library.playlist("favorites")?.title, "喜爱歌曲")
        library.renamePlaylist("one", to: " \n ")
        XCTAssertEqual(library.playlist("one")?.title, "one")
        library.renamePlaylist("one", to: " renamed ")
        XCTAssertEqual(library.playlist("one")?.title, "renamed")
    }

    func testReorderAndInvalidOffsets() {
        let library = library()
        library.addSongs([song("a"), song("b"), song("c")], to: "one")
        library.reorderSongs(in: "one", fromOffsets: IndexSet(integer: 0), toOffset: 3)
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b", "c", "a"])
        library.reorderSongs(in: "one", fromOffsets: IndexSet(integer: 8), toOffset: 0)
        library.reorderSongs(in: "one", fromOffsets: IndexSet(integer: 0), toOffset: 9)
        XCTAssertEqual(library.songs(in: "one").map(\.id), ["b", "c", "a"])
    }

    func testDeleteFolderCleansOnlyContainedPlaylistRecords() {
        let library = library()
        let folder = library.createFolder(named: "folder", in: nil)
        let child = library.createFolder(named: "child", in: folder.id)
        library.move(playlistID: "one", to: child.id)
        for id in ["one", "two"] { library.addSongs([song("a")], to: id) }
        library.deleteFolder(folder.id)
        XCTAssertNil(library.playlist("one"))
        XCTAssertTrue(library.songs(in: "one").isEmpty)
        XCTAssertEqual(library.songs(in: "two").map(\.id), ["a"])
        XCTAssertTrue(library.folders.isEmpty)
    }

    func testDuplicateFolderRecoveryKeepsValidRowsAndOriginalSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("playlists.json")
        let first = PlaylistFolder(id: "a", name: "Same")
        let second = PlaylistFolder(id: "b", name: "Same")
        let child = PlaylistFolder(id: "c", name: "Child", parentID: first.id)
        let saved = PlaylistLibrary.Snapshot(playlists: [], folders: [first, second, first, child],
                                            placement: [:], nextOrder: 3)
        try AtomicJSONStore.write(saved, to: url)
        let original = try Data(contentsOf: url)
        let library = PlaylistLibrary(playlists: [])
        XCTAssertFalse(library.configurePersistence(url: url, songs: []))
        XCTAssertEqual(library.folders(in: nil), [first, second])
        XCTAssertEqual(library.folders(in: first.id), [child])
        XCTAssertNotNil(library.persistenceError)
        library.persist()
        await library.flushPersistence()
        XCTAssertEqual(try Data(contentsOf: url), original)

        let repaired = PlaylistLibrary.Snapshot(playlists: [], folders: [first, second, child],
                                               placement: [:], nextOrder: 3)
        try AtomicJSONStore.write(repaired, to: url)
        XCTAssertTrue(library.configurePersistence(url: url, songs: []))
        XCTAssertNil(library.persistenceError)
        XCTAssertEqual(library.folders, [first, second, child])
    }

    func testSameNamedFolderMenuTargetsKeepIndependentIdentityAndMoveActions() throws {
        let library = library()
        let first = library.createFolder(named: "播放列表", in: nil)
        let second = library.createFolder(named: "播放列表", in: nil)
        let moving = library.createFolder(named: "待移动", in: nil)
        let page = PlaylistsListView(library: library)
        func options() throws -> [LibraryMenuItem] {
            try XCTUnwrap(page.folderSections(try XCTUnwrap(library.folder(moving.id)))
                .flatMap { $0 }.first { $0.title == "移到文件夹" }).children
        }

        let initial = try options()
        XCTAssertEqual(initial.filter { $0.title == "播放列表" }.count, 3)
        XCTAssertEqual(Set(initial.map(\.id)).count, initial.count)
        let firstTarget = try XCTUnwrap(initial.first { $0.id == "folder:" + first.id })
        let secondTarget = try XCTUnwrap(initial.first { $0.id == "folder:" + second.id })
        secondTarget.perform()
        XCTAssertEqual(library.folder(moving.id)?.parentID, second.id)

        library.renameFolder(first.id, to: "改名后的文件夹")
        let renamed = try XCTUnwrap(try options().first { $0.id == firstTarget.id })
        XCTAssertEqual(renamed.title, "改名后的文件夹")
        renamed.perform()
        XCTAssertEqual(library.folder(moving.id)?.parentID, first.id)
        try XCTUnwrap(try options().first { $0.id == "playlist-root" }).perform()
        XCTAssertNil(library.folder(moving.id)?.parentID)
    }
}

@MainActor
final class AlbumMenuTests: XCTestCase {
    func testToolbarDownloadAndDeletionUseCurrentStateAndCallbacks() throws {
        let route = LibraryRoute.album("album")
        let item = LibraryShelfItem(id: "album", title: "album", artwork: .playlist, route: route)
        var downloaded = false
        var requestedRemoval = false
        var requestedDeletion = false
        var actions = CollectionMenuActions()
        actions.canDelete = { $0 == route }
        actions.isDownloaded = { _ in downloaded }
        actions.canDownload = { $0 == route && !downloaded }
        actions.canRemoveDownload = { $0 == route && downloaded }
        actions.download = { _ in downloaded = true }
        actions.removeDownload = { _ in requestedRemoval = true }
        actions.requestDelete = { _ in requestedDeletion = true }
        let initial = actions.toolbarSections(for: item, route: route)
        XCTAssertEqual(initial.first?.map(\.title), ["下载"])
        XCTAssertFalse(initial.flatMap { $0 }.contains { $0.title == "喜爱" || $0.title == "移除下载" })
        let download = try XCTUnwrap(initial.flatMap { $0 }.first { $0.title == "下载" })
        XCTAssertFalse(download.isDisabled)
        download.perform()
        XCTAssertTrue(downloaded)
        let completed = actions.toolbarSections(for: item, route: route)
        XCTAssertEqual(completed.first?.map(\.title), [])
        let removal = try XCTUnwrap(completed.flatMap { $0 }.first { $0.title == "移除下载" })
        XCTAssertFalse(removal.isDisabled)
        removal.perform()
        XCTAssertTrue(requestedRemoval)
        completed.flatMap { $0 }.first { $0.title == "从资料库删除" }?.perform()
        XCTAssertTrue(requestedDeletion)
    }

    func testImportedAlbumDoesNotOfferManagedDownloadRemoval() {
        let route = LibraryRoute.album("imported")
        let item = LibraryShelfItem(id: "imported", title: "Imported", artwork: .missing, route: route)
        let actions = CollectionMenuActions(isDownloaded: { _ in true }, canRemoveDownload: { _ in false })
        let items = actions.toolbarSections(for: item, route: route).flatMap { $0 }
        XCTAssertFalse(items.contains { $0.title == "移除下载" })
    }

    func testLocalAlbumSongFavoriteFeedbackOmitsDownloadPinAndAlbumLink() throws {
        var song = LibrarySongItem(id: "local", title: "Song", artist: "Artist", album: "Album",
                                  albumArtist: "Artist", trackNumber: 1, artwork: .missing)
        var events: [String] = []
        var actions = SongMenuActions()
        actions.toggleFavorite = { _ in events.append("favorite") }
        for selected in [false, true] {
            song.isFavorite = selected
            let items = actions.albumTrackSections(for: song, isDownloaded: true,
                download: {}, removeDownload: {}, notify: { events.append($0.title) }).flatMap { $0 }
            XCTAssertFalse(items.contains {
                ["下载", "置顶歌曲", "取消置顶", "前往专辑", "前往艺人", "从资料库删除", "查看完整歌词"].contains($0.title)
            })
            events.removeAll()
            try XCTUnwrap(items.first { $0.title == (selected ? "撤销" : "喜爱") }).perform()
            XCTAssertEqual(events, selected ? [] : ["favorite", LibraryToast.favorited.title])
        }
    }

    func testOnlineAlbumSongFeedbackAndArtistNavigation() throws {
        let song = LibrarySongItem(id: "netease:42:7", title: "Song", artist: "Artist", album: "Album",
                                  albumArtist: "Artist", trackNumber: 1, artwork: .missing,
                                  onlineAlbumID: 99, artistReferences: [.init(id: "catalog:artist:5", name: "Artist")])
        var events: [String] = []
        var opened: [LibraryRoute] = []
        var actions = SongMenuActions()
        actions.toggleFavorite = { _ in events.append("favorite") }
        actions.playNext = { _ in events.append("next") }
        actions.playLater = { _ in events.append("later") }
        let items = actions.albumTrackSections(for: song, isDownloaded: false,
            download: {}, removeDownload: {}, notify: { events.append($0.title) },
            open: { opened.append($0) }).flatMap { $0 }
        XCTAssertFalse(items.contains { $0.title == "前往专辑" })
        try XCTUnwrap(items.first { $0.title == "喜爱" }).perform()
        XCTAssertEqual(events, ["favorite"], "在线喜爱必须等待请求结果，不能由菜单先报成功")
        for title in ["插播", "添加到队列", "Artist"] {
            try XCTUnwrap(items.first { $0.title == title }).perform()
        }
        XCTAssertEqual(events, ["favorite", "next", "下个播放", "later", "已添加到队列"])
        XCTAssertEqual(opened, [.artist("catalog:artist:5")])
    }

    func testEditablePlaylistSongMenuIncludesRemovalAction() throws {
        let song = LibrarySongItem(id: "netease:1:2", title: "Song", artist: "Artist", album: "Album",
                                   albumArtist: "Artist", trackNumber: 1, artwork: .missing, onlineAlbumID: 3)
        let items = SongMenuActions().rowMenuSections(for: song, removeFromPlaylist: {}, open: { _ in }).flatMap { $0 }
        XCTAssertTrue(items.contains { $0.title == "从歌单移除" })
        XCTAssertFalse(items.contains { $0.title == "置顶歌曲" || $0.title == "取消置顶" })
    }
}

@MainActor
final class QueueMenuTests: XCTestCase {
    func testQueueMenusShareCurrentSourceNamesAndPreserveActionsAndNotifications() throws {
        let song = LibrarySongItem(id: "song", title: "song", artist: "艺人", album: "专辑",
                                   albumArtist: "艺人", trackNumber: 1, artwork: .missing)
        var source: String?
        var events: [String] = []
        let notify: (LibraryToast) -> Void = { events.append($0.title) }
        var songActions = SongMenuActions()
        songActions.playbackSource = { source }
        songActions.playNext = { XCTAssertEqual($0.id, song.id); events.append("next") }
        songActions.playLater = { XCTAssertEqual($0.id, song.id); events.append("later") }

        func check(_ sections: LibraryMenuSections, notifies: Bool) throws {
            let items = try XCTUnwrap(sections.first { $0.contains { $0.title == "插播" } })
            XCTAssertEqual(items.map(\.title), ["插播", source == nil ? "添加到队列" : "随后播放"])
            XCTAssertEqual(items.map(\.subtitle), [nil, source])
            XCTAssertEqual(items.map(\.systemImage), ["text.line.first.and.arrowtriangle.forward",
                                                       "text.line.last.and.arrowtriangle.forward"])
            XCTAssertTrue(items.allSatisfy { !$0.isDisabled })
            events.removeAll()
            for item in items { item.perform() }
            XCTAssertEqual(events, notifies ? ["next", "下个播放", "later", "已添加到队列"] : ["next", "later"])
        }

        let sources: [String?] = [nil, "喜爱歌曲", nil]
        for currentSource in sources {
            source = currentSource
            for route in [LibraryRoute.album("album"), .playlist("playlist")] {
                let item = LibraryShelfItem(id: "item", title: "item", artwork: .missing, route: route)
                var actions = CollectionMenuActions()
                actions.playbackSource = { source }
                actions.playNext = { XCTAssertEqual($0, route); events.append("next") }
                actions.playLater = { XCTAssertEqual($0, route); events.append("later") }
                actions.notify = notify
                try check(actions.sections(for: item, route: route), notifies: true)
                try check(actions.toolbarSections(for: item, route: route), notifies: true)
                try check(actions.pinnedSections(for: item, route: route, tapAction: .open,
                                                setTapAction: { _ in }), notifies: true)
            }
            for downloaded in [false, true] {
                try check(songActions.albumTrackSections(for: song, isDownloaded: downloaded,
                    download: {}, removeDownload: {}, notify: notify), notifies: true)
            }
            try check(songActions.sections(for: song, goToAlbum: {}), notifies: false)
        }
        songActions.notify = notify
        try check(songActions.sections(for: song, goToAlbum: {}), notifies: true)
        try check(songActions.rowMenuSections(for: song) { _ in }, notifies: true)
    }

    func testDisabledQueueMenuKeepsBothItemsWithoutPerformingActionsOrNotifying() {
        var calls = 0
        let items = libraryQueueMenuItems(playbackSource: "喜爱歌曲", isDisabled: true,
                                         playNext: { calls += 1 }, playLater: { calls += 1 },
                                         notify: { _ in calls += 1 })
        XCTAssertEqual(items.map(\.title), ["插播", "随后播放"])
        XCTAssertEqual(items.map(\.subtitle), [nil, "喜爱歌曲"])
        XCTAssertTrue(items.allSatisfy(\.isDisabled))
        for item in items { item.perform() }
        XCTAssertEqual(calls, 0)
    }
}

final class OnlineSongTrailingSwipeTests: XCTestCase {
    func testNewSongShowsOnlyTheHeart() {
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: false, downloadState: .downloaded, canDownload: true), [.like])
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: false, downloadState: .downloading(0.4), canDownload: true), [.like])
    }

    func testLikedSongShowsDownloadThenRemoval() {
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: true, downloadState: nil, canDownload: true), [.download, .removeFromLiked])
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: true, downloadState: .failed("失败"), canDownload: true), [.download, .removeFromLiked])
    }

    func testLikedSongShowsStopWhileDownloadingAndOnlyRemovalWhenFinishedOrUnavailable() {
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: true, downloadState: .queued, canDownload: true), [.stopDownload, .removeFromLiked])
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: true, downloadState: .downloaded, canDownload: true), [.removeFromLiked])
        XCTAssertEqual(OnlineSongTrailingSwipe.actions(isFavorite: true, downloadState: nil, canDownload: false), [.removeFromLiked])
    }

    @MainActor
    func testRemovalSwipePerformsItsEdgeActionOnFullSwipe() {
        let song = LibrarySongItem(id: "song", title: "歌曲", artist: "艺人", album: "专辑", albumArtist: "艺人",
                                   trackNumber: 1, artwork: .missing, isFavorite: true)
        let actions = SongMenuActions()
        let liked = CollectionTrackUI.trailingSwipeConfiguration(
            for: song, mode: .standard(animateFavoriteRemoval: true),
            downloads: nil, songActions: actions, notify: { _ in })
        let playlist = CollectionTrackUI.trailingSwipeConfiguration(
            for: song, mode: .editablePlaylist(remove: { _ in }),
            downloads: nil, songActions: actions, notify: { _ in })
        XCTAssertEqual(liked?.performsFirstActionWithFullSwipe, true)
        XCTAssertEqual(playlist?.performsFirstActionWithFullSwipe, true)
    }
}

@MainActor
final class AppContainerLibrarySongsAggregationTests: XCTestCase {
    private func makeContainer() throws -> (AppContainer, URL) {
        let root = URL.temporaryDirectory.appending(path: "LibrarySongsTests-\(UUID().uuidString)")
        let docs = root.appending(path: "Documents")
        let store = root.appending(path: "Library")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let container = AppContainer(documents: docs, store: store)
        return (container, root)
    }

    func testLibrarySongsFiltersCrossAccountPlaceholdersWithoutShadowingAndBackfillsAddedOrder() throws {
        let (container, root) = try makeContainer()
        defer { try? FileManager.default.removeItem(at: root) }

        let newerDate = Date(timeIntervalSince1970: 1_760_000_000)
        let olderDate = Date(timeIntervalSince1970: 1_750_000_000)
        let otherAccountTrack = LibrarySongItem(
            id: "netease:100:555", title: "Old Account Track", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 1, artwork: .missing, unavailabilityReason: "请登录原账号"
        )
        let currentAccountTrack = LibrarySongItem(
            id: "netease:200:555", title: "Active Account Track", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 1, artwork: .missing, isFavorite: true, favoriteAddedAt: newerDate
        )
        let localDownloadedTrack = LibrarySongItem(
            id: "downloaded-777.flac", title: "Downloaded Track", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 2, artwork: .missing, addedOrder: LibraryRecentAdditions.addedOrder(for: olderDate)
        )
        let onlineDuplicateOfDownloaded = LibrarySongItem(
            id: "netease:200:777", title: "Downloaded Track", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 2, artwork: .missing
        )

        container.catalog.activeArtistOwner = { "200" }
        container.catalog.downloadedOnlineSongID = { $0 == "downloaded-777.flac" ? 777 : nil }
        container.songLibrary.replace([localDownloadedTrack])
        container.songLibrary.replaceOnline([currentAccountTrack, onlineDuplicateOfDownloaded])

        let localPlaylist = try XCTUnwrap(
            container.playlistLibrary.createPlaylist(named: "Local Mix", artwork: .playlist, in: nil)
        )
        _ = container.playlistLibrary.addSongs([otherAccountTrack, localDownloadedTrack], to: localPlaylist.id)
        container.playlistLibrary.replaceOnlinePlaylists(
            items: [
                LibraryPlaylistItem(
                    id: "netease-playlist:200:1", title: "Cloud Mix", artwork: .playlist,
                    addedAt: olderDate, sourceOwnerID: "200"
                )
            ],
            songs: ["netease-playlist:200:1": [onlineDuplicateOfDownloaded]],
            ownerID: "200"
        )

        let aggregated = container.librarySongs
        XCTAssertFalse(aggregated.contains(where: { $0.id == "netease:100:555" }),
                       "Cross-account unavailable placeholder must not appear in librarySongs")
        XCTAssertTrue(aggregated.contains(where: { $0.id == "netease:200:555" }),
                      "Cross-account placeholder must not shadow active account's playable track")
        let matching777 = aggregated.filter { $0.id == "downloaded-777.flac" || $0.id == "netease:200:777" }
        XCTAssertEqual(matching777.count, 1,
                       "Downloaded local track and online track with same online ID must deduplicate")
        let active555 = try XCTUnwrap(aggregated.first(where: { $0.id == "netease:200:555" }))
        XCTAssertEqual(active555.addedOrder, LibraryRecentAdditions.addedOrder(for: newerDate),
                       "Online favorite track should backfill addedOrder from favoriteAddedAt")
    }
}
