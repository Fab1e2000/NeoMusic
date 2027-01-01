import FrontAMPages
import FrontAMPlayer
import SQLite3
import XCTest
@testable import NeoMusic

@MainActor
final class CanonicalIdentityMigrationTests: XCTestCase {
    private struct DownloadIndexFixture: Encodable {
        let records: [NeteaseDownloadRecord]
        var collections: [NeteaseDownloadCollection] = []
        var jobs: [NeteaseDownloadJob] = []
    }

    private func makeTempRoot() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeSession(userID: Int64, nickname: String = "User") throws -> NeteaseSavedSession {
        try NeteaseSavedSession(
            profile: .init(userID: userID, nickname: nickname, avatarURL: nil),
            credential: .init(musicU: "secret-\(userID)")
        )
    }

    private func makeRecord(
        ownerID: Int64?,
        songID: Int64,
        title: String = "Track",
        artist: String = "Artist",
        album: String = "Album",
        albumID: Int64? = 3,
        relativePath: String? = nil,
        downloadedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> NeteaseDownloadRecord {
        let path = relativePath ?? "网易云/\(album) [\(albumID ?? 0)]/\(title) [\(songID)].flac"
        return NeteaseDownloadRecord(
            metadata: .init(
                song: .init(id: songID, title: title, artist: artist, album: album,
                            artworkURL: nil, duration: 180, albumID: albumID),
                albumArtist: artist,
                trackNumber: 1,
                discNumber: 1
            ),
            relativePath: path,
            lyricsRelativePath: nil,
            quality: .lossless,
            downloadedAt: downloadedAt,
            ownerID: ownerID
        )
    }

    private func makeSong(_ id: String, title: String = "Track", isFavorite: Bool = false) -> LibrarySongItem {
        LibrarySongItem(
            id: id,
            title: title,
            artist: "Artist",
            album: "Album",
            albumArtist: "Artist",
            trackNumber: 1,
            artwork: .missing,
            duration: 180,
            isFavorite: isFavorite
        )
    }

    // MARK: 1. Provenance Tag Round-Trip & SQLite v1 -> v2 Schema Migration

    func testProvenanceTagRoundTripForFLACAndMP3AndScanner() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)

        let provenance = LocalTrackProvenance(source: "netease", ownerID: "42", songID: 999)
        let metadata = DownloadedAudioTags.Metadata(
            title: "Provenance Song",
            artist: "Artist",
            album: "Album",
            albumArtist: "Artist",
            trackNumber: 2,
            discNumber: 1,
            lyrics: "[00:01] hi",
            provenance: provenance
        )

        for ext in ["flac", "mp3"] {
            let file = music.appending(path: "test-\(ext).\(ext)")
            try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: ext).write(to: file)
            try await DownloadedAudioTags.write(metadata, to: file)
            let readBack = try await DownloadedAudioTags.read(file)
            XCTAssertEqual(readBack.provenance, provenance, "Tag round-trip failed for \(ext)")
            XCTAssertEqual(readBack.provenance?.canonicalOnlineID, "netease:42:999")
        }

        let scanner = LocalMusicScanner()
        let scan = try await scanner.scan(root: music)
        XCTAssertEqual(scan.tracks.count, 2)
        for track in scan.tracks {
            XCTAssertEqual(track.provenance, provenance, "Scanner missed provenance for \(track.id)")
        }
    }

    func testSQLiteSchemaV1MigratesAdditivelyToV2WithProvenance() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appending(path: "tracks.sqlite")

        // Create a genuine schema v1 database without provenance columns.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let v1SQL = """
            CREATE TABLE local_tracks (
                id TEXT PRIMARY KEY NOT NULL,
                sort_order INTEGER NOT NULL,
                title TEXT NOT NULL,
                artist TEXT NOT NULL,
                album TEXT NOT NULL,
                album_artist TEXT NOT NULL,
                track_number INTEGER NOT NULL,
                duration REAL NOT NULL,
                added_date REAL NOT NULL,
                album_directory TEXT,
                disc_number INTEGER,
                fingerprint_version INTEGER,
                fingerprint_size INTEGER,
                fingerprint_modified REAL,
                fingerprint_covers TEXT,
                artwork_key TEXT,
                artwork_backdrop TEXT,
                year INTEGER
            );
            INSERT INTO local_tracks (id, sort_order, title, artist, album, album_artist, track_number, duration, added_date)
            VALUES ('local/old.flac', 0, 'Old Track', 'Old Artist', 'Old Album', 'Old Artist', 1, 200.0, 1700000000.0);
            PRAGMA user_version = 1;
            """
        XCTAssertEqual(sqlite3_exec(db, v1SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = LocalTrackSQLiteStore()
        let beforeMigration = try XCTUnwrap(store.readAll(at: dbURL))
        XCTAssertEqual(beforeMigration.map(\.id), ["local/old.flac"])
        XCTAssertNil(beforeMigration.first?.provenance)

        let tagged = LocalTrack(
            id: "网易云/Album [3]/Tagged [12].flac",
            title: "Tagged",
            artist: "Artist",
            album: "Album",
            albumArtist: "Artist",
            trackNumber: 1,
            duration: 180,
            artworkData: nil,
            addedDate: Date(timeIntervalSince1970: 1_700_000_000),
            provenance: LocalTrackProvenance(source: "netease", ownerID: "7", songID: 12)
        )
        XCTAssertTrue(try store.applyDiff(previous: beforeMigration, next: beforeMigration + [tagged], at: dbURL))

        let afterMigration = try XCTUnwrap(store.readAll(at: dbURL))
        XCTAssertEqual(afterMigration.count, 2)
        XCTAssertEqual(afterMigration[0].id, "local/old.flac")
        XCTAssertNil(afterMigration[0].provenance)
        XCTAssertEqual(afterMigration[1].id, tagged.id)
        XCTAssertEqual(afterMigration[1].provenance, tagged.provenance)
    }

    // MARK: 2. Canonical Identity Stability Across Download & Delete

    func testCanonicalIDRemainsStableAcrossDownloadAndDeleteWithoutDuplicates() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let canonicalID = OnlineSongIdentity.format(owner: 7, song: 12)
        let path = "网易云/Album [3]/Song [12].flac"
        let file = music.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)

        let record = makeRecord(ownerID: 7, songID: 12, title: "Song", relativePath: path)
        try AtomicJSONStore.write(DownloadIndexFixture(records: [record]), to: root.appending(path: "index.json"))

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let session = try makeSession(userID: 7)
        let account = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )

        let app = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: root.appending(path: "LocalState"))
        await app.runtime.restoreCachedState()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()
        await store.activate(session)
        await integration.restore()

        // Put canonical song into local playlist, online catalog, and active queue.
        let onlineSong = makeSong(canonicalID, title: "Song", isFavorite: true)
        app.songLibrary.replaceOnline([onlineSong])
        app.playlistLibrary.restoreOnlineIdentity(ownerID: "7")
        let playlist = try XCTUnwrap(app.playlistLibrary.createPlaylist(named: "Mix", artwork: .playlist, in: nil))
        _ = app.playlistLibrary.addSongs([onlineSong], to: playlist.id)
        app.player.play([onlineSong], from: "Mix", shuffled: false)
        let originalEntryID = try XCTUnwrap(app.player.currentEntryID)

        // Simulate file scanned as backing asset -> must NOT appear in localSongs or duplicate in songs.
        app.runtime.apply([LocalTrack(
            id: path, title: "Song", artist: "Artist", album: "Album", albumArtist: "Artist",
            trackNumber: 1, duration: 180, artworkData: nil, addedDate: Date(),
            provenance: LocalTrackProvenance(source: "netease", ownerID: "7", songID: 12)
        )])
        await integration.publishMetadataAsync()

        XCTAssertTrue(app.songLibrary.localSongs.isEmpty, "Owned download must never enter localSongs")
        XCTAssertEqual(app.songLibrary.allSongs.map(\.id), [canonicalID], "Canonical ID must not duplicate")
        XCTAssertTrue(app.offlineBacking.hasBacking(for: canonicalID))
        XCTAssertEqual(app.playlistLibrary.songs(in: playlist.id).map(\.id), [canonicalID])
        XCTAssertEqual(app.player.current.id, canonicalID)
        XCTAssertEqual(app.player.currentEntryID, originalEntryID)

        // Delete the offline download -> logical ID remains identical everywhere; only backing clears.
        try await store.remove(songIDs: [12])
        await integration.publishMetadataAsync()

        XCTAssertFalse(app.offlineBacking.hasBacking(for: canonicalID))
        XCTAssertEqual(app.playlistLibrary.songs(in: playlist.id).map(\.id), [canonicalID])
        XCTAssertEqual(app.player.current.id, canonicalID)
        XCTAssertEqual(app.player.currentEntryID, originalEntryID)
        withExtendedLifetime(integration) {}
    }

    // MARK: 3 & 4. Strict Multi-Account & Guest/Logout Isolation + Signed-In Offline Playback

    func testStrictMultiAccountIsolationAndLogoutIsolation() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let pathA = "网易云/Album [3]/Song [12].flac"
        let pathB = "网易云/Album [3]/Song [12] (2).flac"
        let pureLocalPath = "Local/Pure.flac"
        let validFLAC = try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac")
        for rel in [pathA, pathB, pureLocalPath] {
            let url = music.appending(path: rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try validFLAC.write(to: url)
        }

        let recordA = makeRecord(ownerID: 100, songID: 12, title: "Shared Song", relativePath: pathA)
        let recordB = makeRecord(ownerID: 200, songID: 12, title: "Shared Song", relativePath: pathB)
        try AtomicJSONStore.write(
            DownloadIndexFixture(records: [recordA, recordB]),
            to: root.appending(path: "index.json")
        )

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let sessionA = try makeSession(userID: 100, nickname: "Alice")
        let sessionB = try makeSession(userID: 200, nickname: "Bob")

        var currentSession: NeteaseSavedSession? = sessionA
        let account = NeteaseAccount(
            readSession: { currentSession },
            saveSession: { currentSession = $0 },
            deleteSession: { currentSession = nil },
            validateCredential: { _ in currentSession?.profile ?? sessionA.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            downloads: store
        )

        let app = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: root.appending(path: "LocalState"))
        await app.runtime.restoreCachedState()
        let integration = DownloadMusicIntegration(account: account, container: app)
        integration.connect()
        await store.activate(sessionA)
        await integration.restore()

        let scannedTracks = [
            LocalTrack(id: pathA, title: "Shared Song", artist: "Artist", album: "Album", albumArtist: "Artist",
                       trackNumber: 1, duration: 180, artworkData: nil, addedDate: Date(),
                       provenance: LocalTrackProvenance(source: "netease", ownerID: "100", songID: 12)),
            LocalTrack(id: pathB, title: "Shared Song", artist: "Artist", album: "Album", albumArtist: "Artist",
                       trackNumber: 1, duration: 180, artworkData: nil, addedDate: Date(),
                       provenance: LocalTrackProvenance(source: "netease", ownerID: "200", songID: 12)),
            LocalTrack(id: pureLocalPath, title: "Pure Local", artist: "Local", album: "Local Album", albumArtist: "Local",
                       trackNumber: 1, duration: 180, artworkData: nil, addedDate: Date(), provenance: nil)
        ]
        app.runtime.apply(scannedTracks)
        await integration.publishMetadataAsync()

        let idA = OnlineSongIdentity.format(owner: 100, song: 12)
        let idB = OnlineSongIdentity.format(owner: 200, song: 12)

        // User A sees ONLY User A's backing and pure local songs; User B's download never leaks.
        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [pureLocalPath])
        XCTAssertTrue(app.offlineBacking.hasBacking(for: idA))
        XCTAssertFalse(app.offlineBacking.hasBacking(for: idB))
        XCTAssertEqual(app.offlineBacking.audioURL(for: idA, root: music)?.path, music.appending(path: pathA).path)
        XCTAssertNil(app.offlineBacking.audioURL(for: idB, root: music))
        XCTAssertEqual(app.songLibrary.offlineBackedSongs.map(\.id), [idA])
        XCTAssertEqual(app.downloadedSongs.map(\.id), [idA, pureLocalPath])

        // Switch to User B: User A's backing disappears immediately; User B's backing activates.
        currentSession = sessionB
        await store.activate(sessionB)
        await integration.publishMetadataAsync()

        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [pureLocalPath])
        XCTAssertFalse(app.offlineBacking.hasBacking(for: idA))
        XCTAssertTrue(app.offlineBacking.hasBacking(for: idB))
        XCTAssertEqual(app.songLibrary.offlineBackedSongs.map(\.id), [idB])
        XCTAssertEqual(app.downloadedSongs.map(\.id), [idB, pureLocalPath])

        // User B deletes song 12 -> MUST delete only User B's record & file, leaving User A intact!
        try await store.remove(songIDs: [12])
        await integration.publishMetadataAsync()
        XCTAssertFalse(app.offlineBacking.hasBacking(for: idB))
        XCTAssertFalse(FileManager.default.fileExists(atPath: music.appending(path: pathB).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appending(path: pathA).path))

        // Log out to Guest: neither A nor B's owned backings are visible, but pure local stays playable.
        currentSession = nil
        await store.activate(nil)
        await integration.publishMetadataAsync()
        XCTAssertNil(app.offlineBacking.activeOwnerID)
        XCTAssertTrue(app.offlineBacking.activeBackingsByID.isEmpty)
        XCTAssertTrue(app.songLibrary.offlineBackedSongs.isEmpty)
        XCTAssertEqual(app.downloadedSongs.map(\.id), [pureLocalPath])
        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [pureLocalPath])

        // Switch back to User A (even while offline): User A's backing is immediately restored and playable!
        currentSession = sessionA
        await store.activate(sessionA)
        await integration.publishMetadataAsync()
        XCTAssertTrue(app.offlineBacking.hasBacking(for: idA))
        XCTAssertEqual(app.songLibrary.offlineBackedSongs.map(\.id), [idA])
        XCTAssertEqual(app.downloadedSongs.map(\.id), [idA, pureLocalPath])
        XCTAssertNotNil(app.offlineBacking.audioURL(for: idA, root: music))
        withExtendedLifetime(integration) {}
    }

    // MARK: 5. Zero-Data-Loss Legacy Migration (Playlists, Account Prefs, Queue, UserDefaults, Index)

    func testLegacyPersistenceNormalizesLosslesslyAndIdempotently() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = autoplayTestDefaults()

        let legacyPath = "网易云/Album [3]/Song [12].flac"
        let canonicalID = OnlineSongIdentity.format(owner: 7, song: 12)
        let pureLocalID = "Imported/Pure.flac"
        let unownedLegacyPath = "网易云/LegacyUnowned/Old.flac"
        let map = [legacyPath: canonicalID]

        // 5a. UserDefaults: owned path removed; pure local and unowned legacy paths preserved.
        defaults.set([legacyPath, pureLocalID, unownedLegacyPath], forKey: AppDefaultsKey.favoriteSongs)
        defaults.set([legacyPath: 100.0, pureLocalID: 200.0, unownedLegacyPath: 300.0], forKey: AppDefaultsKey.favoriteSongDates)
        defaults.set([legacyPath, pureLocalID], forKey: AppDefaultsKey.pinnedSongs)
        defaults.set([legacyPath, pureLocalID], forKey: AppDefaultsKey.hiddenSongs)

        // 5b. PlaylistLibrary: local playlist with dual-ID (legacy + canonical) + pure local + songAddedAt max-merge.
        let playlistLibrary = PlaylistLibrary(playlists: [])
        playlistLibrary.restoreOnlineIdentity(ownerID: "7")
        let playlistURL = root.appending(path: "playlists.json")
        XCTAssertTrue(playlistLibrary.configurePersistence(url: playlistURL, songs: []))
        let playlist = try XCTUnwrap(playlistLibrary.createPlaylist(named: "Mixed", artwork: .playlist, in: nil))
        let canonicalSong = makeSong(canonicalID, title: "Song")
        let legacySong = makeSong(legacyPath, title: "Song")
        let pureLocalSong = makeSong(pureLocalID, title: "Pure")
        _ = playlistLibrary.addSongs([legacySong, pureLocalSong, canonicalSong], to: playlist.id)

        // Also seed online playlist localTracks preference containing the legacy path.
        playlistLibrary.configureOnlineService(StubPlaylistOnlineService(
            localTrackLookup: { id in [legacySong, pureLocalSong, canonicalSong].first { $0.id == id } }
        ))
        let accountPlaylistID = PlaylistRouteIdentity.accountID(owner: 7, playlistID: 88)
        var accountItem = LibraryPlaylistItem(
            id: accountPlaylistID, title: "Cloud Mix", artwork: .playlist, sourceOwnerID: "7"
        )
        accountItem.isAccountEditable = true
        playlistLibrary.replaceOnlinePlaylists(items: [accountItem], songs: [accountPlaylistID: []], ownerID: "7")
        try await playlistLibrary.saveLocalTracks(
            [PlaylistLocalTrack(id: legacyPath, before: nil), PlaylistLocalTrack(id: pureLocalID, before: nil)],
            in: accountPlaylistID
        )
        XCTAssertEqual(playlistLibrary.songs(in: accountPlaylistID).map(\.id), [legacyPath, pureLocalID])

        // 5c. NowPlayingModel: persisted queue with legacy path ID preserving entryID UUID & elapsed.
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, elapsed: 0)
        let queueURL = root.appending(path: "playback.json")
        player.configurePlayback(resolveURL: { _ in nil }, persistenceURL: queueURL)
        player.play([legacySong, pureLocalSong], from: "Mixed", shuffled: false)
        let preservedEntryID = try XCTUnwrap(player.currentEntryID)
        let preservedSecondEntryID = try XCTUnwrap(player.occurrences.last?.id)

        // Run normalization pass #1.
        let changed1 = LegacySongIDNormalizer.normalizeAll(
            map: map,
            defaults: defaults,
            playlistLibrary: playlistLibrary,
            player: player,
            resolveSong: { id in id == canonicalID ? canonicalSong : nil }
        )
        XCTAssertTrue(changed1)

        // Verify UserDefaults
        XCTAssertEqual(defaults.stringArray(forKey: AppDefaultsKey.favoriteSongs), [pureLocalID, unownedLegacyPath])
        let favDates = try XCTUnwrap(defaults.dictionary(forKey: AppDefaultsKey.favoriteSongDates) as? [String: Double])
        XCTAssertNil(favDates[legacyPath])
        XCTAssertEqual(favDates[pureLocalID], 200.0)
        XCTAssertEqual(favDates[unownedLegacyPath], 300.0)
        XCTAssertEqual(defaults.stringArray(forKey: AppDefaultsKey.pinnedSongs), [pureLocalID])
        XCTAssertEqual(defaults.stringArray(forKey: AppDefaultsKey.hiddenSongs), [pureLocalID])

        // Verify PlaylistLibrary earliest-position deduplication & online localTracks normalization
        XCTAssertEqual(playlistLibrary.songs(in: playlist.id).map(\.id), [canonicalID, pureLocalID])
        XCTAssertEqual(playlistLibrary.songs(in: accountPlaylistID).map(\.id), [canonicalID, pureLocalID])

        // Verify NowPlayingModel canonicalization preserving exact occurrence UUIDs
        XCTAssertEqual(player.queue.map(\.id), [canonicalID, pureLocalID])
        XCTAssertEqual(player.occurrences.map(\.id), [preservedEntryID, preservedSecondEntryID])

        // Run normalization pass #2: MUST be strictly idempotent (no-op).
        let changed2 = LegacySongIDNormalizer.normalizeAll(
            map: map,
            defaults: defaults,
            playlistLibrary: playlistLibrary,
            player: player,
            resolveSong: { id in id == canonicalID ? canonicalSong : nil }
        )
        XCTAssertFalse(changed2, "Second normalization pass must be a no-op")
    }

    func testLegacyOwnerlessIndexBackfillsUnambiguousOwnerAndPreservesTrulyUnownedRecord() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let ownedPath = "网易云/Album [3]/Inferred [10].flac"
        let orphanPath = "网易云/Album [4]/Orphan [20].flac"
        for rel in [ownedPath, orphanPath] {
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }

        let inferredRecord = makeRecord(ownerID: nil, songID: 10, title: "Inferred", relativePath: ownedPath)
        let orphanRecord = makeRecord(ownerID: nil, songID: 20, title: "Orphan", relativePath: orphanPath)
        let collection = NeteaseDownloadCollection(
            kind: .playlist, id: 500, ownerID: 7, title: "My List",
            artist: "User", orderedSongIDs: [10]
        )
        try AtomicJSONStore.write(
            DownloadIndexFixture(records: [inferredRecord, orphanRecord], collections: [collection]),
            to: root.appending(path: "index.json")
        )

        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let store = NeteaseDownloadStore(directory: root, musicDirectory: music, transport: transport)
        let session = try makeSession(userID: 7)
        await store.activate(session)
        await store.restore()

        // Record 10 had unambiguous collection owner 7 -> backfilled into owner 7's records!
        XCTAssertEqual(store.records[10]?.ownerID, 7)
        XCTAssertEqual(store.records[10]?.canonicalLogicalID, "netease:7:10")
        // Record 20 had no owner anywhere -> preserved safely in unownedRecords (not deleted, not forced into owner 7).
        XCTAssertNil(store.records[20])
        XCTAssertEqual(store.unownedRecords[20]?.relativePath, orphanPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: music.appending(path: orphanPath).path))
    }

    // MARK: 6 & 7. Missing index.json Self-Healing Provenance & Pure Local File Inside 网易云/

    func testMissingIndexSelfHealingProvenanceAndUserImportedFileInsideNeteaseFolder() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let music = AppStoragePaths.musicDirectory(in: root)
        let taggedPath = "网易云/Album [3]/Tagged [12].flac"
        let userImportedPath = "网易云/UserDrop/MyBootleg.flac"

        for rel in [taggedPath, userImportedPath] {
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac").write(to: file)
        }
        try await DownloadedAudioTags.write(
            .init(title: "Tagged", artist: "Artist", album: "Album", albumArtist: "Artist",
                  trackNumber: 1, discNumber: 1,
                  provenance: LocalTrackProvenance(source: "netease", ownerID: "42", songID: 12)),
            to: music.appending(path: taggedPath)
        )

        let scanner = LocalMusicScanner()
        let scanned = try await scanner.scan(root: music)
        XCTAssertEqual(scanned.tracks.count, 2)

        // No index.json exists (Guest mode). Tagged track MUST NOT leak into localSongs; user-imported file MUST remain local.
        let app = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: root.appending(path: "LocalState"))
        app.runtime.apply(scanned.tracks)

        XCTAssertEqual(app.songLibrary.localSongs.map(\.id), [userImportedPath])
        XCTAssertTrue(app.offlineBacking.ownedBackingPaths.contains(taggedPath))
        XCTAssertFalse(app.offlineBacking.ownedBackingPaths.contains(userImportedPath))
        XCTAssertEqual(app.offlineBacking.legacyPathToLogicalID[taggedPath], "netease:42:12")
        XCTAssertTrue(app.offlineBacking.activeBackingsByID.isEmpty, "Guest must never see owner 42's backing")
    }

    // MARK: 8. Active Playing Download Deletion (Online Fallback vs Offline Clean Stop)

    func testDeletingActiveOfflineBackingPreservesCanonicalIDAndOccurrence() async throws {
        let canonicalID = OnlineSongIdentity.format(owner: 7, song: 12)
        let song = makeSong(canonicalID, title: "Active Track")
        var hasBacking = true
        let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, elapsed: 0)
        player.configureOfflineSongs(StubManagedDownloadQuery(
            offline: { id in (hasBacking && id == canonicalID) ? song : nil }
        ))
        player.restoreOnlineIdentity(ownerID: "7")
        player.play([song], from: "Test", shuffled: false)
        let originalEntryID = try XCTUnwrap(player.currentEntryID)

        // Reconcile while backed -> recognized as offline song.
        player.reconcileAvailability(songs: [])
        XCTAssertTrue(player.offlineSongIDs.contains(canonicalID))

        // Delete backing while keeping the same owner -> canonical ID & occurrence stay intact, offline badge clears.
        hasBacking = false
        player.reconcileAvailability(songs: [])

        XCTAssertEqual(player.current.id, canonicalID, "Logical ID must stay unchanged")
        XCTAssertEqual(player.currentEntryID, originalEntryID, "Queue occurrence UUID must stay unchanged")
        XCTAssertFalse(player.offlineSongIDs.contains(canonicalID))
    }
}
