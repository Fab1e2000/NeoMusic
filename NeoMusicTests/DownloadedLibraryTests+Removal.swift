import FrontAMPages
import FrontAMPlayer
import XCTest
@testable import NeoMusic

extension DownloadedLibraryTests {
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

    func testUnchangedCacheWriteStillExcludesPurgedSong() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appending(path: "tracks.sqlite")
        let track = LocalTrack(id: "replaced.flac", title: "Old", artist: "Artist", album: "Album",
                               albumArtist: "Artist", trackNumber: 1, duration: 1, artworkData: nil, addedDate: Date())
        let cache = LocalLibraryTrackCache()
        try await cache.write([track], to: index)
        let retained = try await cache.write([track], to: index) { [track.id] }
        XCTAssertTrue(retained.isEmpty)
        let saved = try await LocalLibraryTrackCache().read(from: index)
        XCTAssertEqual(saved, [])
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
        var titleAtCompletion: String?
        runtime.enqueueImport(path) { titleAtCompletion = app.songLibrary.localSong(id: path)?.title }
        XCTAssertNil(titleAtCompletion)
        await gate.release()
        await stale.value
        XCTAssertEqual(titleAtCompletion, "测试曲目")
        let index = root.appending(path: "tracks.sqlite")
        let immediate = try await LocalLibraryTrackCache().read(from: index)
        XCTAssertFalse(immediate?.contains { $0.title == old.title } == true)
        XCTAssertFalse(runtime.isScanning)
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
