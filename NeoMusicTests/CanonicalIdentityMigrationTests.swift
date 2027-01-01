import FrontAMPages
import FrontAMPlayer
import Observation
import SQLite3
import Synchronization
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

    // MARK: 9. AppRuntime Cold-Start Legacy Upgrade, Airplane-Mode First Frame & Corrupt-Index Retry

    private final class OfflineURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    private func makeOfflineMusicClient() -> NeteaseMusicClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineURLProtocol.self]
        let session = URLSession(configuration: config)
        return NeteaseMusicClient(transport: NeteaseAccountClient(session: session, deviceID: "TESTDEVICE12345678901234567890123456"))
    }

    private struct MusicSummaryFixture: Encodable {
        let playlists: [NeteaseMusicPlaylist]
        let liked: Set<Int64>
        let times: [Int64: Date]
        let favoritesPreview: NeteasePlaylistDetail?
        var hasCompleteLikes: Bool? = true
        var individuallyKnownLikes: Set<Int64>? = []
    }

    private struct PlaybackProgressFixture: Encodable {
        let snapshotID: UUID
        let entryID: UUID
        let index: Int
        let elapsed: Double
    }

    private func seedLegacyColdStartDiskState(
        root: URL,
        stateDir: URL,
        onlineDir: URL,
        ownerID: Int64,
        legacyPath: String,
        pureLocalPath: String,
        hiddenPureLocalPath: String,
        unownedLegacyPath: String,
        queueEntryID1: UUID,
        queueEntryID2: UUID,
        writeValidIndex: Bool
    ) async throws -> (playlistID: String, onlinePlaylistID: String, canonicalID: String) {
        let music = AppStoragePaths.musicDirectory(in: root)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: onlineDir, withIntermediateDirectories: true)

        let validFLAC = try NeteaseDownloadedAudioTests.fixture("audio-local-tags", extension: "flac")
        for rel in [legacyPath, pureLocalPath, hiddenPureLocalPath] {
            let file = music.appending(path: rel)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try validFLAC.write(to: file)
        }

        // 1. Seed genuine SQLite v1 tracks.sqlite (no provenance columns).
        let dbURL = stateDir.appending(path: "tracks.sqlite")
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
            VALUES ('\(legacyPath)', 0, 'Legacy Cloud Song', 'Cloud Artist', 'Cloud Album', 'Cloud Artist', 1, 215.0, 1700000000.0);
            INSERT INTO local_tracks (id, sort_order, title, artist, album, album_artist, track_number, duration, added_date)
            VALUES ('\(pureLocalPath)', 1, 'Pure Local Song', 'Local Artist', 'Local Album', 'Local Artist', 1, 180.0, 1700000001.0);
            INSERT INTO local_tracks (id, sort_order, title, artist, album, album_artist, track_number, duration, added_date)
            VALUES ('\(hiddenPureLocalPath)', 2, 'Hidden Pure Local Song', 'Local Artist', 'Local Album', 'Local Artist', 2, 180.0, 1700000002.0);
            PRAGMA user_version = 1;
            """
        XCTAssertEqual(sqlite3_exec(db, v1SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let canonicalID = OnlineSongIdentity.format(owner: ownerID, song: 12)

        // 2. Seed download index.json (valid or corrupt).
        let indexURL = root.appending(path: "index.json")
        if writeValidIndex {
            let record = makeRecord(ownerID: ownerID, songID: 12, title: "Legacy Cloud Song", artist: "Cloud Artist",
                                    album: "Cloud Album", relativePath: legacyPath)
            try AtomicJSONStore.write(DownloadIndexFixture(records: [record]), to: indexURL)
        } else {
            try Data("corrupt-index-json".utf8).write(to: indexURL)
        }

        // 3. Seed playlists.json with legacy file-path ID + pure local ID.
        let localPlaylistID = "local-mix-1"
        let snapshot = PlaylistLibrary.Snapshot(
            playlists: [
                PlaylistLibrary.SavedPlaylist(
                    id: "favorites", title: "喜爱歌曲", description: "", showsOnProfile: false,
                    isFavorite: false, isPinned: true, isSystem: true,
                    addedOrder: 0, lastPlayedOrder: 0, updatedOrder: 0, artworkData: nil, songs: []
                ),
                PlaylistLibrary.SavedPlaylist(
                    id: localPlaylistID, title: "Legacy Mix", description: "", showsOnProfile: false,
                    isFavorite: false, isPinned: false, isSystem: false,
                    addedOrder: 1, lastPlayedOrder: 0, updatedOrder: 1, artworkData: nil,
                    songs: [legacyPath, pureLocalPath]
                )
            ],
            folders: [],
            placement: [:],
            nextOrder: 1001,
            onlineSongs: nil,
            songAddedAt: [legacyPath: Date(timeIntervalSince1970: 1_700_000_100),
                          pureLocalPath: Date(timeIntervalSince1970: 1_700_000_200)],
            downloadedPreferences: nil
        )
        try AtomicJSONStore.write(snapshot, to: stateDir.appending(path: "playlists.json"))

        // 4. Seed online-playlist-preferences-<owner>.json with legacy localTracks anchor.
        let onlinePlaylistID = PlaylistRouteIdentity.accountID(owner: ownerID, playlistID: 88)
        let onlinePrefs: [String: PlaylistLibrary.OnlinePreference] = [
            onlinePlaylistID: PlaylistLibrary.OnlinePreference(
                favorite: false,
                pinned: true,
                folder: nil,
                firstSeen: Date(timeIntervalSince1970: 1_700_000_000),
                lastPlayed: nil,
                retained: nil,
                localTracks: [
                    PlaylistLocalTrack(id: legacyPath, before: nil),
                    PlaylistLocalTrack(id: pureLocalPath, before: nil)
                ]
            )
        ]
        try AtomicJSONStore.write(
            onlinePrefs,
            to: stateDir.appending(path: "online-playlist-preferences-\(ownerID).json")
        )

        // 5. Seed playback.json + playback.json.progress with legacy path ID & exact elapsed progress.
        let snapshotID = UUID()
        let legacySnapshot = PlaybackSongSnapshot(makeSong(legacyPath, title: "Legacy Cloud Song"))
        let localSnapshot = PlaybackSongSnapshot(makeSong(pureLocalPath, title: "Pure Local Song"))
        let savedQueue = NowPlayingModel.SavedQueue(
            snapshotID: snapshotID,
            ids: [legacyPath, pureLocalPath],
            index: 0,
            elapsed: 10,
            repeatMode: .off,
            shuffled: false,
            entryIDs: [queueEntryID1, queueEntryID2],
            songs: [legacySnapshot, localSnapshot]
        )
        let queueURL = stateDir.appending(path: "playback.json")
        try AtomicJSONStore.write(savedQueue, to: queueURL)
        try AtomicJSONStore.write(
            PlaybackProgressFixture(snapshotID: snapshotID, entryID: queueEntryID1, index: 0, elapsed: 42.5),
            to: queueURL.appendingPathExtension("progress")
        )

        // 6. Seed NeteasePageCache with cached online library (favorites + editable playlist 88 + songs).
        let favoritesPlaylist = NeteaseMusicPlaylist(
            id: 70, title: "我喜欢的音乐", creator: "Alice", creatorID: ownerID,
            artworkURL: nil, trackCount: 260, isFavorites: true, specialType: 5
        )
        let editablePlaylist = NeteaseMusicPlaylist(
            id: 88, title: "Cloud Mix", creator: "Alice", creatorID: ownerID,
            artworkURL: nil, trackCount: 0, isFavorites: false, specialType: 0
        )
        let previewSongs: [NeteaseMusicSong] = (1...260).map { idx in
            let sid = idx == 1 ? Int64(12) : Int64(1000 + idx)
            return NeteaseMusicSong(
                id: sid,
                title: sid == 12 ? "Legacy Cloud Song" : "Online Song \(sid)",
                artist: sid == 12 ? "Cloud Artist" : "Artist",
                album: sid == 12 ? "Cloud Album" : "Album",
                artworkURL: nil,
                duration: 215,
                albumID: 3
            )
        }
        let previewDetail = NeteasePlaylistDetail(
            playlist: favoritesPlaylist,
            songs: previewSongs,
            addedTimes: [:],
            trackIDs: previewSongs.map(\.id),
            loadedTrackCount: previewSongs.count
        )
        let pages = NeteasePageCache(directory: onlineDir)
        try await pages.save(
            MusicSummaryFixture(
                playlists: [favoritesPlaylist, editablePlaylist],
                liked: [12],
                times: [12: Date(timeIntervalSince1970: 1_700_000_000)],
                favoritesPreview: previewDetail
            ),
            scope: String(ownerID),
            key: "library"
        )

        // 7. Seed UserDefaults.standard (backed up/restored by caller) with legacy + pure local + unowned paths.
        let defaults = UserDefaults.standard
        defaults.set([legacyPath, pureLocalPath, unownedLegacyPath], forKey: AppDefaultsKey.favoriteSongs)
        defaults.set([legacyPath: 100.0, pureLocalPath: 200.0, unownedLegacyPath: 300.0], forKey: AppDefaultsKey.favoriteSongDates)
        defaults.set([legacyPath, pureLocalPath], forKey: AppDefaultsKey.pinnedSongs)
        defaults.set([legacyPath, hiddenPureLocalPath], forKey: AppDefaultsKey.hiddenSongs)

        return (localPlaylistID, onlinePlaylistID, canonicalID)
    }

    private func backupAndRestoreStandardDefaults() -> () -> Void {
        let defaults = UserDefaults.standard
        let keys = [
            AppDefaultsKey.favoriteSongs,
            AppDefaultsKey.favoriteSongDates,
            AppDefaultsKey.pinnedSongs,
            AppDefaultsKey.hiddenSongs
        ]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, defaults.object(forKey: $0)) })
        return {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
    }

    private func waitUntil(timeout: TimeInterval = 5, _ predicate: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            if Date() > deadline { XCTFail("Timed out waiting for condition"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testAppRuntimeColdStartUpgradeAndAirplaneModeOfflineFirstFrame() async throws {
        let restoreDefaults = backupAndRestoreStandardDefaults()
        defer { restoreDefaults() }

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appending(path: "LocalState", directoryHint: .isDirectory)
        let onlineDir = root.appending(path: "OnlineCache", directoryHint: .isDirectory)
        let widgetDir = root.appending(path: "WidgetStore", directoryHint: .isDirectory)
        let musicDir = AppStoragePaths.musicDirectory(in: root)
        let ownerID: Int64 = 7
        let legacyPath = "网易云/Cloud Album [3]/Legacy Cloud Song [12].flac"
        let pureLocalPath = "Local/Pure.flac"
        let hiddenPureLocalPath = "Local/HiddenPure.flac"
        let unownedLegacyPath = "网易云/LegacyUnowned/Orphan.flac"
        let entryID1 = UUID()
        let entryID2 = UUID()

        let seeded = try await seedLegacyColdStartDiskState(
            root: root, stateDir: stateDir, onlineDir: onlineDir, ownerID: ownerID,
            legacyPath: legacyPath, pureLocalPath: pureLocalPath, hiddenPureLocalPath: hiddenPureLocalPath,
            unownedLegacyPath: unownedLegacyPath,
            queueEntryID1: entryID1, queueEntryID2: entryID2, writeValidIndex: true
        )

        // (a) Cold-start upgrade: gate credential revalidation so we inspect exact FIRST-FRAME state
        // right at completeInitialPresentation() BEFORE restoreRemainingOnlineContent() completes.
        let session = try makeSession(userID: ownerID, nickname: "Alice")
        let transport1 = NeteaseDownloadTransport(spool: root.appending(path: "Transfers1"), configuration: .ephemeral)
        defer { transport1.invalidate() }
        let downloadStore1 = NeteaseDownloadStore(client: makeOfflineMusicClient(), directory: root,
                                                  musicDirectory: musicDir, defaults: autoplayTestDefaults(),
                                                  transport: transport1)
        let musicStore1 = NeteaseMusicStore(client: makeOfflineMusicClient(), directory: onlineDir,
                                            defaults: autoplayTestDefaults())
        var validationResult: Result<NeteaseProfile, Error>?
        var releaseValidation: CheckedContinuation<NeteaseProfile, Error>?
        let completeValidation: @MainActor (Result<NeteaseProfile, Error>) -> Void = { result in
            guard validationResult == nil else { return }
            validationResult = result
            if let continuation = releaseValidation {
                releaseValidation = nil
                continuation.resume(with: result)
            }
        }
        let account1 = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in
                if let validationResult {
                    return try validationResult.get()
                }
                return try await withCheckedThrowingContinuation { continuation in
                    releaseValidation = continuation
                }
            },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: musicStore1, downloads: downloadStore1
        )
        let container1 = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: stateDir)
        let widget1 = NowPlayingWidgetCoordinator(baseURL: widgetDir, reloadTimelines: {})
        let runtime1 = AppRuntime(account: account1, container: container1, widgetCoordinator: widget1)
        defer {
            completeValidation(.failure(CancellationError()))
            runtime1.startupTask?.cancel()
            container1.player.shutdownPlayback()
        }

        runtime1.start()
        try await waitUntil { container1.runtime.isInitialPresentationReady }
        await widget1.waitForPendingPublish()

        // First-frame Bug B check: download session & offline backing MUST be active BEFORE initial presentation.
        XCTAssertEqual(downloadStore1.userID, ownerID)
        XCTAssertTrue(container1.offlineBacking.hasBacking(for: seeded.canonicalID))
        XCTAssertEqual(container1.songLibrary.offlineBackedSongs.map(\.id), [seeded.canonicalID])
        XCTAssertFalse(container1.songLibrary.localSongs.contains { $0.id == legacyPath })

        // First-frame Bug A check: local playlists normalized with real metadata (never .unavailable).
        let migratedLocalSongs = container1.playlistLibrary.songs(in: seeded.playlistID)
        XCTAssertEqual(migratedLocalSongs.map(\.id), [seeded.canonicalID, pureLocalPath])
        XCTAssertEqual(migratedLocalSongs.first?.title, "Legacy Cloud Song")
        XCTAssertNil(migratedLocalSongs.first?.unavailabilityReason)

        // Online playlist preferences normalized in memory AND persisted on disk.
        XCTAssertEqual(
            container1.playlistLibrary.onlinePreferences[seeded.onlinePlaylistID]?.localTracks?.map(\.id),
            [seeded.canonicalID, pureLocalPath]
        )

        // Queue normalized preserving exact occurrence UUIDs, elapsed progress from .progress, and offline backing.
        XCTAssertEqual(container1.player.queue.map(\.id), [seeded.canonicalID, pureLocalPath])
        XCTAssertEqual(container1.player.occurrences.map(\.id), [entryID1, entryID2])
        XCTAssertEqual(container1.player.elapsed, 42.5, accuracy: 0.01)
        XCTAssertTrue(container1.player.offlineSongIDs.contains(seeded.canonicalID))
        XCTAssertFalse(container1.player.unavailableIDs.contains(seeded.canonicalID))

        // UserDefaults cleaned of owned legacy path while preserving pure local & unowned legacy paths.
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.favoriteSongs), [pureLocalPath, unownedLegacyPath])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.pinnedSongs), [pureLocalPath])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.hiddenSongs), [hiddenPureLocalPath])

        // Initial widget snapshot populated on first frame with canonical song.
        let initialWidgetSnapshot = NowPlayingWidgetStore.readSnapshot(baseURL: widgetDir)
        XCTAssertEqual(initialWidgetSnapshot.sourceKind, .queue)
        XCTAssertEqual(initialWidgetSnapshot.current?.id, seeded.canonicalID)
        XCTAssertEqual(initialWidgetSnapshot.current?.title, "Legacy Cloud Song")

        // Flush persistence and finish first runtime cleanly before testing deferred >250 publish & airplane cold start.
        await container1.playlistLibrary.flushPersistence()
        await container1.player.flushQueuePersistence()
        let persistedPrefs = try XCTUnwrap(
            AtomicJSONStore.read(
                [String: PlaylistLibrary.OnlinePreference].self,
                from: stateDir.appending(path: "online-playlist-preferences-\(ownerID).json")
            )
        )
        XCTAssertEqual(persistedPrefs[seeded.onlinePlaylistID]?.localTracks?.map(\.id), [seeded.canonicalID, pureLocalPath])
        completeValidation(.success(session.profile))
        await runtime1.startupTask?.value
        container1.player.shutdownPlayback()

        // (a2) Verify deferred >250-song onlineLibrary.schedulePublish() normalization path:
        // Re-seed legacy preference on disk, preload >250 songs into musicStore so music.onChange defers via
        // schedulePublish(), then verify finishPendingPublication() -> publishMetadataAsync() -> normalizeLegacyPersistence()
        // normalizes online-playlist-preferences-<owner>.json cleanly.
        let deferredPrefs: [String: PlaylistLibrary.OnlinePreference] = [
            seeded.onlinePlaylistID: PlaylistLibrary.OnlinePreference(
                favorite: false, pinned: true, folder: nil, firstSeen: nil, lastPlayed: nil, retained: nil,
                localTracks: [PlaylistLocalTrack(id: legacyPath, before: nil)]
            )
        ]
        try AtomicJSONStore.write(deferredPrefs, to: stateDir.appending(path: "online-playlist-preferences-\(ownerID).json"))
        let transportDeferred = NeteaseDownloadTransport(spool: root.appending(path: "TransfersDeferred"), configuration: .ephemeral)
        defer { transportDeferred.invalidate() }
        let downloadStoreDeferred = NeteaseDownloadStore(client: makeOfflineMusicClient(), directory: root,
                                                         musicDirectory: musicDir, defaults: autoplayTestDefaults(),
                                                         transport: transportDeferred)
        let musicStoreDeferred = NeteaseMusicStore(client: makeOfflineMusicClient(), directory: onlineDir,
                                                   defaults: autoplayTestDefaults())
        let accountDeferred = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: musicStoreDeferred, downloads: downloadStoreDeferred
        )
        let containerDeferred = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: stateDir)
        let widgetDeferred = NowPlayingWidgetCoordinator(baseURL: widgetDir, reloadTimelines: {})
        let runtimeDeferred = AppRuntime(account: accountDeferred, container: containerDeferred, widgetCoordinator: widgetDeferred)
        defer { containerDeferred.player.shutdownPlayback() }
        await containerDeferred.runtime.restoreCachedState()
        await accountDeferred.restoreCachedContent()
        await accountDeferred.resumeRestoredDownloads()
        // Populate 260 songs BEFORE connecting onlineLibrary so first music.onChange has published == nil
        // and songs.count > 250, forcing deferred schedulePublish()!
        let largeSongs: [NeteaseMusicSong] = (1...260).map { idx in
            NeteaseMusicSong(id: Int64(idx == 1 ? 12 : 2000 + idx), title: "Song \(idx)", artist: "A",
                             album: "Al", artworkURL: nil, duration: 180, albumID: 3)
        }
        let largePlaylist = NeteaseMusicPlaylist(id: 88, title: "Cloud Mix", creator: "Alice", creatorID: ownerID,
                                                 artworkURL: nil, trackCount: 260, isFavorites: false, specialType: 0)
        musicStoreDeferred.playlists = [largePlaylist]
        musicStoreDeferred.apply(NeteasePlaylistDetail(playlist: largePlaylist, songs: largeSongs, addedTimes: [:],
                                                       trackIDs: largeSongs.map(\.id), loadedTrackCount: largeSongs.count),
                                 persist: false)
        XCTAssertGreaterThan(musicStoreDeferred.songs.count, 250)
        runtimeDeferred.downloads.connectStore()
        runtimeDeferred.onlineLibrary.connectStore()
        containerDeferred.installOnlineServices(OnlineServiceAssembly.make(
            container: containerDeferred,
            downloads: runtimeDeferred.downloads,
            onlineLibrary: runtimeDeferred.onlineLibrary,
            home: nil
        ))
        musicStoreDeferred.onChange?() // Defers via schedulePublish() because songs.count > 250
        XCTAssertNil(containerDeferred.playlistLibrary.onlineOwnerID, "Deferred >250 publish must still be pending before finishPendingPublication")
        await runtimeDeferred.onlineLibrary.finishPendingPublication()
        XCTAssertEqual(containerDeferred.playlistLibrary.onlineOwnerID, String(ownerID))
        await runtimeDeferred.downloads.publishMetadataAsync()
        _ = runtimeDeferred.downloads.normalizeLegacyPersistence()
        await containerDeferred.playlistLibrary.flushPersistence()
        // Song 12 is already in playlist 88's remote order, so legacy anchor deduplicates cleanly!
        XCTAssertEqual(containerDeferred.playlistLibrary.onlinePreferences[seeded.onlinePlaylistID]?.localTracks, [])

        // (b) Airplane-mode signed-in cold start over the migrated disk state:
        let transport2 = NeteaseDownloadTransport(spool: root.appending(path: "Transfers2"), configuration: .ephemeral)
        defer { transport2.invalidate() }
        let downloadStore2 = NeteaseDownloadStore(client: makeOfflineMusicClient(), directory: root,
                                                  musicDirectory: musicDir, defaults: autoplayTestDefaults(),
                                                  transport: transport2)
        let musicStore2 = NeteaseMusicStore(client: makeOfflineMusicClient(), directory: onlineDir,
                                            defaults: autoplayTestDefaults())
        let account2 = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in throw URLError(.notConnectedToInternet) },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: musicStore2, downloads: downloadStore2
        )
        let container2 = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: stateDir)
        let widgetDir2 = root.appending(path: "WidgetStore2", directoryHint: .isDirectory)
        let widget2 = NowPlayingWidgetCoordinator(baseURL: widgetDir2, reloadTimelines: {})
        let runtime2 = AppRuntime(account: account2, container: container2, widgetCoordinator: widget2)
        defer {
            runtime2.startupTask?.cancel()
            container2.player.shutdownPlayback()
        }

        try await LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: {})) {
            runtime2.start()
            try await waitUntil { container2.runtime.isInitialPresentationReady }
            await widget2.waitForPendingPublish()

            XCTAssertEqual(downloadStore2.userID, ownerID)
            XCTAssertTrue(container2.offlineBacking.hasBacking(for: seeded.canonicalID))
            XCTAssertEqual(container2.songLibrary.offlineBackedSongs.map(\.id), [seeded.canonicalID])
            XCTAssertEqual(container2.player.current.id, seeded.canonicalID)
            XCTAssertTrue(container2.player.offlineSongIDs.contains(seeded.canonicalID))
            XCTAssertFalse(container2.player.unavailableIDs.contains(seeded.canonicalID))
            XCTAssertEqual(container2.player.elapsed, 42.5, accuracy: 0.01)

            let offlineWidgetSnapshot = NowPlayingWidgetStore.readSnapshot(baseURL: widgetDir2)
            XCTAssertEqual(offlineWidgetSnapshot.sourceKind, .queue)
            XCTAssertEqual(offlineWidgetSnapshot.current?.id, seeded.canonicalID)
            await runtime2.startupTask?.value
        }
    }

    func testAppRuntimeCorruptIndexRetryStorageRestoreMigratesLegacyPersistence() async throws {
        let restoreDefaults = backupAndRestoreStandardDefaults()
        defer { restoreDefaults() }

        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateDir = root.appending(path: "LocalState", directoryHint: .isDirectory)
        let onlineDir = root.appending(path: "OnlineCache", directoryHint: .isDirectory)
        let widgetDir = root.appending(path: "WidgetStore", directoryHint: .isDirectory)
        let musicDir = AppStoragePaths.musicDirectory(in: root)
        let ownerID: Int64 = 7
        let legacyPath = "网易云/Cloud Album [3]/Legacy Cloud Song [12].flac"
        let pureLocalPath = "Local/Pure.flac"
        let hiddenPureLocalPath = "Local/HiddenPure.flac"
        let unownedLegacyPath = "网易云/LegacyUnowned/Orphan.flac"
        let entryID1 = UUID()
        let entryID2 = UUID()

        let seeded = try await seedLegacyColdStartDiskState(
            root: root, stateDir: stateDir, onlineDir: onlineDir, ownerID: ownerID,
            legacyPath: legacyPath, pureLocalPath: pureLocalPath, hiddenPureLocalPath: hiddenPureLocalPath,
            unownedLegacyPath: unownedLegacyPath,
            queueEntryID1: entryID1, queueEntryID2: entryID2, writeValidIndex: false
        )

        let session = try makeSession(userID: ownerID, nickname: "Alice")
        let transport = NeteaseDownloadTransport(spool: root.appending(path: "Transfers"), configuration: .ephemeral)
        defer { transport.invalidate() }
        let downloadStore = NeteaseDownloadStore(client: makeOfflineMusicClient(), directory: root,
                                                 musicDirectory: musicDir, defaults: autoplayTestDefaults(),
                                                 transport: transport)
        let musicStore = NeteaseMusicStore(client: makeOfflineMusicClient(), directory: onlineDir,
                                           defaults: autoplayTestDefaults())
        let account = NeteaseAccount(
            readSession: { session }, saveSession: { _ in }, deleteSession: {},
            validateCredential: { _ in session.profile },
            cachedAvatar: { _ in nil }, loadAvatar: { _ in Data() }, clearAvatarCache: {},
            music: musicStore, downloads: downloadStore
        )
        let container = AppContainer(albumDefaults: autoplayTestDefaults(), documents: root, store: stateDir)
        let widget = NowPlayingWidgetCoordinator(baseURL: widgetDir, reloadTimelines: {})
        let runtime = AppRuntime(account: account, container: container, widgetCoordinator: widget)
        defer {
            runtime.startupTask?.cancel()
            container.player.shutdownPlayback()
        }

        runtime.start()
        try await waitUntil { container.runtime.isInitialPresentationReady }
        await runtime.startupTask?.value

        // Corrupt index must be preserved untouched and reported; legacy stores stay unmigrated until repaired.
        XCTAssertFalse(downloadStore.isRestored)
        XCTAssertNil(downloadStore.userID)
        XCTAssertNotNil(container.downloads.storageRestoreError)
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "index.json")), Data("corrupt-index-json".utf8))

        // Repair index.json on disk and run retryStorageRestore().
        let record = makeRecord(ownerID: ownerID, songID: 12, title: "Legacy Cloud Song", artist: "Cloud Artist",
                                album: "Cloud Album", relativePath: legacyPath)
        try AtomicJSONStore.write(DownloadIndexFixture(records: [record]), to: root.appending(path: "index.json"))

        await container.downloads.retryStorageRestore()
        await container.playlistLibrary.flushPersistence()
        await container.player.flushQueuePersistence()

        // Session MUST be activated and ALL legacy stores migrated cleanly with full metadata!
        XCTAssertTrue(downloadStore.isRestored)
        XCTAssertEqual(downloadStore.userID, ownerID)
        XCTAssertNil(container.downloads.storageRestoreError)
        XCTAssertTrue(container.offlineBacking.hasBacking(for: seeded.canonicalID))

        let localSongsAfterRetry = container.playlistLibrary.songs(in: seeded.playlistID)
        XCTAssertEqual(localSongsAfterRetry.map(\.id), [seeded.canonicalID, pureLocalPath])
        XCTAssertEqual(localSongsAfterRetry.first?.title, "Legacy Cloud Song")
        XCTAssertNil(localSongsAfterRetry.first?.unavailabilityReason)

        XCTAssertEqual(
            container.playlistLibrary.onlinePreferences[seeded.onlinePlaylistID]?.localTracks?.map(\.id),
            [seeded.canonicalID, pureLocalPath]
        )

        XCTAssertEqual(container.player.queue.map(\.id), [seeded.canonicalID, pureLocalPath])
        XCTAssertEqual(container.player.occurrences.map(\.id), [entryID1, entryID2])
        XCTAssertEqual(container.player.elapsed, 42.5, accuracy: 0.01)
        XCTAssertTrue(container.player.offlineSongIDs.contains(seeded.canonicalID))
        XCTAssertFalse(container.player.unavailableIDs.contains(seeded.canonicalID))

        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.favoriteSongs), [pureLocalPath, unownedLegacyPath])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.pinnedSongs), [pureLocalPath])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: AppDefaultsKey.hiddenSongs), [hiddenPureLocalPath])
    }

    // MARK: 10. OfflineBackingRegistry Per-ID Observation Isolation

    func testOfflineBackingRegistryPerIDObservationDoesNotInvalidateUnrelatedSongs() {
        let registry = OfflineBackingRegistry()
        let idA = OnlineSongIdentity.format(owner: 7, song: 101)
        let idB = OnlineSongIdentity.format(owner: 7, song: 202)
        let songA = makeSong(idA, title: "Song A")
        let songB = makeSong(idB, title: "Song B")
        let backingA = OfflineBacking(
            logicalID: idA, ownerID: "7", remoteSongID: 101,
            relativePath: "网易云/Album/A.flac", lyricsRelativePath: nil,
            qualityRawValue: "lossless", downloadedAt: Date(timeIntervalSince1970: 100), song: songA
        )
        let backingB = OfflineBacking(
            logicalID: idB, ownerID: "7", remoteSongID: 202,
            relativePath: "网易云/Album/B.flac", lyricsRelativePath: nil,
            qualityRawValue: "lossless", downloadedAt: Date(timeIntervalSince1970: 200), song: songB
        )
        registry.update(
            activeOwnerID: "7",
            activeBackings: [idB: backingB],
            allOwnedPathToLogicalID: [backingB.relativePath: idB]
        )

        let invalidationsA = Atomic(0)
        let invalidationsB = Atomic(0)
        let invalidationsBulk = Atomic(0)

        withObservationTracking {
            _ = registry.hasBacking(for: idA)
        } onChange: {
            invalidationsA.add(1, ordering: .relaxed)
        }
        withObservationTracking {
            _ = registry.hasBacking(for: idB)
        } onChange: {
            invalidationsB.add(1, ordering: .relaxed)
        }
        withObservationTracking {
            _ = registry.activeBackingsByID.count
        } onChange: {
            invalidationsBulk.add(1, ordering: .relaxed)
        }

        // Adding song A MUST notify song A's observer and bulk dictionary observer, but NOT song B's observer!
        registry.update(
            activeOwnerID: "7",
            activeBackings: [idA: backingA, idB: backingB],
            allOwnedPathToLogicalID: [backingA.relativePath: idA, backingB.relativePath: idB]
        )
        XCTAssertEqual(invalidationsA.load(ordering: .relaxed), 1, "Updating song A must trigger observation for song A")
        XCTAssertEqual(invalidationsB.load(ordering: .relaxed), 0, "Updating song A must NOT invalidate unrelated song B")
        XCTAssertEqual(invalidationsBulk.load(ordering: .relaxed), 1, "Bulk activeBackingsByID readers must still be notified")

        // Removing song A MUST notify song A's observer again, without invalidating song B!
        withObservationTracking {
            _ = registry.backing(for: idA)
        } onChange: {
            invalidationsA.add(1, ordering: .relaxed)
        }
        withObservationTracking {
            _ = registry.backing(for: idB)
        } onChange: {
            invalidationsB.add(1, ordering: .relaxed)
        }

        registry.removeBackings(logicalIDs: [idA], removedPaths: [backingA.relativePath])
        XCTAssertEqual(invalidationsA.load(ordering: .relaxed), 2, "Removing song A must trigger observation for song A")
        XCTAssertEqual(invalidationsB.load(ordering: .relaxed), 0, "Removing song A must NOT invalidate unrelated song B")
    }

    // MARK: 11. Live Playback Hot-Swap & Active Download Deletion (Online Reload vs Offline Stop)

    func testLivePlaybackHotSwapAndActiveDownloadDeletionOnlineAndOffline() async throws {
        let localFile = try PlayerTestFixtures.silentAudio(seconds: 8)
        defer { try? FileManager.default.removeItem(at: localFile) }
        let (server, baseURL) = try await serveAudio(localFile)
        defer { server.cancel() }
        let remoteURL = baseURL.appendingPathComponent("stream.wav")

        let canonicalID = OnlineSongIdentity.format(owner: 7, song: 12)
        let song = makeSong(canonicalID, title: "Live Track")
        let engine = LocalPlaybackEngine()
        let model = NowPlayingModel(queue: [song], currentIndex: 0, isPlaying: false, makeAudioEngine: { engine })
        let stateURL = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            model.shutdownPlayback()
            try? FileManager.default.removeItem(at: stateURL)
        }

        let hasOfflineBacking = Atomic(false)
        model.configurePlayback(resolveResource: { _ in
            if hasOfflineBacking.load(ordering: .relaxed) {
                return PlaybackResource(url: localFile, quality: "lossless", isDownloaded: true)
            }
            return PlaybackResource(url: remoteURL, quality: "standard", isDownloaded: false)
        }, persistenceURL: stateURL)
        model.configureOfflineSongs(StubManagedDownloadQuery(
            offline: { id in (hasOfflineBacking.load(ordering: .relaxed) && id == canonicalID) ? song : nil }
        ))
        model.restoreOnlineIdentity(ownerID: "7")
        model.repeatMode = .off

        // 1. Start streaming online track over HTTP.
        let originalEntryID = try XCTUnwrap(model.currentEntryID)
        model.startCurrent(at: 1.5)
        await model.waitForResourceResolution()
        try await waitUntil { !engine.isLoading }
        XCTAssertTrue(engine.isStreamingNetwork)
        XCTAssertFalse(model.isPlayingDownloadedResource)
        XCTAssertEqual(model.actualQuality, "standard")
        XCTAssertEqual(model.currentEntryID, originalEntryID)

        // 2. Download completes while streaming -> hot-swaps seamlessly to local downloaded file.
        hasOfflineBacking.store(true, ordering: .relaxed)
        model.reconcileOfflineAvailability()
        await model.waitForResourceResolution()
        try await waitUntil { !engine.isLoading }
        XCTAssertFalse(engine.isStreamingNetwork)
        XCTAssertTrue(model.isPlayingDownloadedResource)
        XCTAssertEqual(model.actualQuality, "lossless")
        XCTAssertEqual(model.current.id, canonicalID)
        XCTAssertEqual(model.currentEntryID, originalEntryID)

        // 3. Active downloaded file deleted while ONLINE -> reloads stream without error or queue disruption.
        try await LibraryNetworkAccess.$override.withValue(.init(isOffline: { false }, reportOffline: {})) {
            hasOfflineBacking.store(false, ordering: .relaxed)
            model.reconcileOfflineAvailability()
            await model.waitForResourceResolution()
            try await waitUntil { !engine.isLoading }
            XCTAssertTrue(engine.isStreamingNetwork)
            XCTAssertFalse(model.isPlayingDownloadedResource)
            XCTAssertEqual(model.actualQuality, "standard")
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.current.id, canonicalID)
            XCTAssertEqual(model.currentEntryID, originalEntryID)
        }

        // 4. Switch back to downloaded playback, resume active playback, then delete while OFFLINE ->
        // stops cleanly with "已移除本地下载文件，请联网播放" while preserving canonical ID & occurrence.
        hasOfflineBacking.store(true, ordering: .relaxed)
        model.reconcileOfflineAvailability()
        await model.waitForResourceResolution()
        try await waitUntil { !engine.isLoading }
        XCTAssertTrue(model.isPlayingDownloadedResource)
        model.isPlaying = true

        LibraryNetworkAccess.$override.withValue(.init(isOffline: { true }, reportOffline: {})) {
            hasOfflineBacking.store(false, ordering: .relaxed)
            model.reconcileOfflineAvailability()
        }
        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(model.isPlayingDownloadedResource)
        XCTAssertNil(model.actualQuality)
        XCTAssertEqual(model.errorMessage, "已移除本地下载文件，请联网播放")
        XCTAssertEqual(model.current.id, canonicalID)
        XCTAssertEqual(model.currentEntryID, originalEntryID)
    }
}
