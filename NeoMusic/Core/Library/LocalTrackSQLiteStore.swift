import Foundation
import SQLite3

struct LocalTrackSQLiteStore {
    private static let schemaVersion: Int32 = 2
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct StoreError: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { "本地曲库索引读写失败（\(code)）：\(message)" }
        var isCorruptDatabase: Bool { code == SQLITE_NOTADB || code == SQLITE_CORRUPT }
    }

    private final class Connection {
        let handle: OpaquePointer
        init(handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close_v2(handle) }
    }

    func readAll(at url: URL) throws -> [LocalTrack]? {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let connection = try open(at: url, create: false)
        return try withExtendedLifetime(connection) { try readExistingRows(database: connection.handle) }
    }

    func distinctArtworkKeys(at url: URL) throws -> Set<String>? {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let connection = try open(at: url, create: false)
        return try withExtendedLifetime(connection) {
            let db = connection.handle
            let query = try prepare("SELECT DISTINCT artwork_key FROM local_tracks WHERE artwork_key IS NOT NULL", database: db)
            defer { sqlite3_finalize(query) }
            var keys: Set<String> = []
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(query)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW else { throw failure(db, code: status) }
                if let key = optionalText(query, column: 0) { keys.insert(key) }
            }
            return keys
        }
    }

    @discardableResult
    func applyDiff(previous: [LocalTrack]?, next: [LocalTrack], at url: URL) throws -> Bool {
        try Task.checkCancellation()
        if let previous, previous == next, FileManager.default.fileExists(atPath: url.path) {
            return false
        }
        do {
            return try performDiffWrite(previous: previous, next: next, at: url)
        } catch let error as StoreError where error.isCorruptDatabase {
            try removeDatabaseFiles(at: url)
            return try performDiffWrite(previous: nil, next: next, at: url)
        }
    }

    private func performDiffWrite(previous: [LocalTrack]?, next: [LocalTrack], at url: URL) throws -> Bool {
        try Task.checkCancellation()
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let connection = try open(at: url, create: true)
        return try withExtendedLifetime(connection) {
            let db = connection.handle
            try initializeSchema(database: db)

            let baseline: [LocalTrack]
            if let previous {
                baseline = previous
            } else {
                baseline = try readExistingRows(database: db)
            }
            if baseline == next && FileManager.default.fileExists(atPath: url.path) && previous != nil {
                return false
            }

            var oldByID: [String: (index: Int, track: LocalTrack)] = Dictionary(minimumCapacity: baseline.count)
            for (index, track) in baseline.enumerated() {
                oldByID[track.id] = (index, track)
            }
            var nextIDs: Set<String> = Set(minimumCapacity: next.count)
            var toUpsert: [(index: Int, track: LocalTrack)] = []
            for (index, track) in next.enumerated() {
                nextIDs.insert(track.id)
                if let old = oldByID[track.id], old.index == index, old.track == track {
                    continue
                }
                toUpsert.append((index, track))
            }
            let toDelete = baseline.compactMap { nextIDs.contains($0.id) ? nil : $0.id }

            if toDelete.isEmpty && toUpsert.isEmpty && previous != nil {
                return false
            }

            try execute("BEGIN IMMEDIATE", database: db)
            var committed = false
            defer { if !committed { try? execute("ROLLBACK", database: db) } }

            if !toDelete.isEmpty {
                let deleteStatement = try prepare("DELETE FROM local_tracks WHERE id = ?", database: db)
                defer { sqlite3_finalize(deleteStatement) }
                for id in toDelete {
                    try Task.checkCancellation()
                    sqlite3_reset(deleteStatement)
                    sqlite3_clear_bindings(deleteStatement)
                    try bindText(id, at: 1, to: deleteStatement, database: db)
                    try finish(deleteStatement, database: db)
                }
            }

            if !toUpsert.isEmpty {
                let upsertStatement = try prepare("""
                    INSERT INTO local_tracks (
                        id, sort_order, title, artist, album, album_artist, track_number, duration,
                        added_date, album_directory, disc_number,
                        fingerprint_version, fingerprint_size, fingerprint_modified, fingerprint_covers,
                        artwork_key, artwork_backdrop, year,
                        provenance_source, provenance_owner_id, provenance_song_id
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        sort_order = excluded.sort_order,
                        title = excluded.title,
                        artist = excluded.artist,
                        album = excluded.album,
                        album_artist = excluded.album_artist,
                        track_number = excluded.track_number,
                        duration = excluded.duration,
                        added_date = excluded.added_date,
                        album_directory = excluded.album_directory,
                        disc_number = excluded.disc_number,
                        fingerprint_version = excluded.fingerprint_version,
                        fingerprint_size = excluded.fingerprint_size,
                        fingerprint_modified = excluded.fingerprint_modified,
                        fingerprint_covers = excluded.fingerprint_covers,
                        artwork_key = excluded.artwork_key,
                        artwork_backdrop = excluded.artwork_backdrop,
                        year = excluded.year,
                        provenance_source = excluded.provenance_source,
                        provenance_owner_id = excluded.provenance_owner_id,
                        provenance_song_id = excluded.provenance_song_id
                    """, database: db)
                defer { sqlite3_finalize(upsertStatement) }
                let encoder = JSONEncoder()
                var encodedBackdrops: [String: Data] = [:]
                for (index, track) in toUpsert {
                    try Task.checkCancellation()
                    sqlite3_reset(upsertStatement)
                    sqlite3_clear_bindings(upsertStatement)
                    try bindTrack(track, sortOrder: index, to: upsertStatement, encoder: encoder,
                                  encodedBackdrops: &encodedBackdrops, database: db)
                    try finish(upsertStatement, database: db)
                }
            }

            try Task.checkCancellation()
            try execute("COMMIT", database: db)
            committed = true
            return true
        }
    }

    func removeDatabaseFiles(at url: URL) throws {
        let manager = FileManager.default
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let candidate = URL(fileURLWithPath: url.path + suffix)
            if manager.fileExists(atPath: candidate.path) {
                try manager.removeItem(at: candidate)
            }
        }
    }

    private func readExistingRows(database db: OpaquePointer) throws -> [LocalTrack] {
        let version = (try? readUserVersion(database: db)) ?? 0
        let hasProvenance = version >= 2
        let sql = hasProvenance
            ? """
            SELECT id, title, artist, album, album_artist, track_number, duration,
                   added_date, album_directory, disc_number,
                   fingerprint_version, fingerprint_size, fingerprint_modified, fingerprint_covers,
                   artwork_key, artwork_backdrop, year,
                   provenance_source, provenance_owner_id, provenance_song_id
            FROM local_tracks
            ORDER BY sort_order ASC
            """
            : """
            SELECT id, title, artist, album, album_artist, track_number, duration,
                   added_date, album_directory, disc_number,
                   fingerprint_version, fingerprint_size, fingerprint_modified, fingerprint_covers,
                   artwork_key, artwork_backdrop, year
            FROM local_tracks
            ORDER BY sort_order ASC
            """
        let query = try prepare(sql, database: db)
        defer { sqlite3_finalize(query) }
        let decoder = JSONDecoder()
        var tracks: [LocalTrack] = []
        var decodedBackdrops: [String: AlbumArtworkBackdrop] = [:]
        var decodedCovers: [String: [String]] = ["[]": []]
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw failure(db, code: status) }
            tracks.append(try decodeRow(query, hasProvenance: hasProvenance, decoder: decoder, decodedBackdrops: &decodedBackdrops, decodedCovers: &decodedCovers))
        }
        return tracks
    }

    private func open(at url: URL, create: Bool) throws -> Connection {
        try Task.checkCancellation()
        var handle: OpaquePointer?
        let flags: Int32 = (create ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX
        let status = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let error = failure(handle, code: status)
            sqlite3_close_v2(handle)
            throw error
        }
        let connection = Connection(handle: handle)
        try check(sqlite3_busy_timeout(handle, 1_000), database: handle)
        try? execute("PRAGMA temp_store = MEMORY", database: handle)
        try? execute("PRAGMA cache_size = -8000", database: handle)
        try? execute("PRAGMA mmap_size = 33554432", database: handle)
        return connection
    }

    private func readUserVersion(database db: OpaquePointer) throws -> Int32 {
        let statement = try prepare("PRAGMA user_version", database: db)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(statement, 0)
    }

    private func initializeSchema(database db: OpaquePointer) throws {
        let currentVersion = (try? readUserVersion(database: db)) ?? 0
        if currentVersion == Self.schemaVersion {
            try execute("PRAGMA synchronous = NORMAL", database: db)
            return
        }
        try execute("PRAGMA journal_mode = WAL", database: db)
        try execute("PRAGMA synchronous = NORMAL", database: db)
        if currentVersion == 1 {
            try execute("ALTER TABLE local_tracks ADD COLUMN provenance_source TEXT", database: db)
            try execute("ALTER TABLE local_tracks ADD COLUMN provenance_owner_id TEXT", database: db)
            try execute("ALTER TABLE local_tracks ADD COLUMN provenance_song_id INTEGER", database: db)
            try execute("PRAGMA user_version = \(Self.schemaVersion)", database: db)
            return
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS local_tracks (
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
                artwork_backdrop BLOB,
                year INTEGER,
                provenance_source TEXT,
                provenance_owner_id TEXT,
                provenance_song_id INTEGER
            ) WITHOUT ROWID
            """, database: db)
        try execute("CREATE INDEX IF NOT EXISTS idx_local_tracks_sort ON local_tracks(sort_order)", database: db)
        try execute("CREATE INDEX IF NOT EXISTS idx_local_tracks_artwork_key ON local_tracks(artwork_key) WHERE artwork_key IS NOT NULL", database: db)
        try execute("PRAGMA user_version = \(Self.schemaVersion)", database: db)
    }

    private func bindTrack(_ track: LocalTrack, sortOrder: Int, to statement: OpaquePointer,
                           encoder: JSONEncoder, encodedBackdrops: inout [String: Data],
                           database db: OpaquePointer) throws {
        try bindText(track.id, at: 1, to: statement, database: db)
        try check(sqlite3_bind_int64(statement, 2, Int64(sortOrder)), database: db)
        try bindText(track.title, at: 3, to: statement, database: db)
        try bindText(track.artist, at: 4, to: statement, database: db)
        try bindText(track.album, at: 5, to: statement, database: db)
        try bindText(track.albumArtist, at: 6, to: statement, database: db)
        try check(sqlite3_bind_int64(statement, 7, Int64(track.trackNumber)), database: db)
        try check(sqlite3_bind_double(statement, 8, track.duration), database: db)
        try check(sqlite3_bind_double(statement, 9, track.addedDate.timeIntervalSinceReferenceDate), database: db)
        try bindOptionalText(track.albumDirectory, at: 10, to: statement, database: db)
        try bindOptionalInt(track.discNumber, at: 11, to: statement, database: db)
        if let fingerprint = track.fingerprint {
            try check(sqlite3_bind_int64(statement, 12, Int64(fingerprint.version)), database: db)
            try check(sqlite3_bind_int64(statement, 13, Int64(fingerprint.size)), database: db)
            try bindOptionalDouble(fingerprint.modified?.timeIntervalSinceReferenceDate, at: 14, to: statement, database: db)
            let coversJSON = fingerprint.covers.isEmpty ? "[]" : String(decoding: try encoder.encode(fingerprint.covers), as: UTF8.self)
            try bindText(coversJSON, at: 15, to: statement, database: db)
        } else {
            try check(sqlite3_bind_null(statement, 12), database: db)
            try check(sqlite3_bind_null(statement, 13), database: db)
            try check(sqlite3_bind_null(statement, 14), database: db)
            try check(sqlite3_bind_null(statement, 15), database: db)
        }
        try bindOptionalText(track.artworkKey, at: 16, to: statement, database: db)
        if let backdrop = track.artworkBackdrop {
            let data: Data
            if let key = track.artworkKey, let cached = encodedBackdrops[key] {
                data = cached
            } else {
                let encoded = try encoder.encode(backdrop)
                if let key = track.artworkKey { encodedBackdrops[key] = encoded }
                data = encoded
            }
            try bindBlob(data, at: 17, to: statement, database: db)
        } else {
            try check(sqlite3_bind_null(statement, 17), database: db)
        }
        try bindOptionalInt(track.year, at: 18, to: statement, database: db)
        try bindOptionalText(track.provenance?.source, at: 19, to: statement, database: db)
        try bindOptionalText(track.provenance?.ownerID, at: 20, to: statement, database: db)
        try bindOptionalInt64(track.provenance?.songID, at: 21, to: statement, database: db)
    }

    private func decodeRow(_ statement: OpaquePointer, hasProvenance: Bool, decoder: JSONDecoder,
                           decodedBackdrops: inout [String: AlbumArtworkBackdrop],
                           decodedCovers: inout [String: [String]]) throws -> LocalTrack {
        let id = requiredText(statement, column: 0)
        let title = requiredText(statement, column: 1)
        let artist = requiredText(statement, column: 2)
        let album = requiredText(statement, column: 3)
        let albumArtist = requiredText(statement, column: 4)
        let trackNumber = Int(sqlite3_column_int64(statement, 5))
        let duration = sqlite3_column_double(statement, 6)
        let addedDate = Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 7))
        let albumDirectory = optionalText(statement, column: 8)
        let discNumber = optionalInt(statement, column: 9)

        let fingerprint: LocalFileFingerprint?
        if sqlite3_column_type(statement, 10) != SQLITE_NULL {
            let version = Int(sqlite3_column_int64(statement, 10))
            let size = Int(sqlite3_column_int64(statement, 11))
            let modified = optionalDouble(statement, column: 12).map(Date.init(timeIntervalSinceReferenceDate:))
            var validCovers: [String]? = []
            if let coversText = optionalText(statement, column: 13) {
                if let cached = decodedCovers[coversText] {
                    validCovers = cached
                } else if let parsed = try? decoder.decode([String].self, from: Data(coversText.utf8)) {
                    decodedCovers[coversText] = parsed
                    validCovers = parsed
                } else {
                    validCovers = nil
                }
            }
            fingerprint = validCovers.map {
                LocalFileFingerprint(version: version, size: size, modified: modified, covers: $0)
            }
        } else {
            fingerprint = nil
        }

        let artworkKey = optionalText(statement, column: 14)
        let artworkBackdrop: AlbumArtworkBackdrop?
        if sqlite3_column_type(statement, 15) != SQLITE_NULL {
            if let artworkKey, let cached = decodedBackdrops[artworkKey] {
                artworkBackdrop = cached
            } else if let blob = optionalBlob(statement, column: 15),
                      let decoded = try? decoder.decode(AlbumArtworkBackdrop.self, from: blob) {
                if let artworkKey { decodedBackdrops[artworkKey] = decoded }
                artworkBackdrop = decoded
            } else {
                artworkBackdrop = nil
            }
        } else {
            artworkBackdrop = nil
        }
        let year = optionalInt(statement, column: 16)
        let provenance: LocalTrackProvenance?
        if hasProvenance, let source = optionalText(statement, column: 17), !source.isEmpty {
            provenance = LocalTrackProvenance(
                source: source,
                ownerID: optionalText(statement, column: 18),
                songID: optionalInt64(statement, column: 19)
            )
        } else {
            provenance = nil
        }

        return LocalTrack(
            id: id,
            title: title,
            artist: artist,
            album: album,
            albumArtist: albumArtist,
            trackNumber: trackNumber,
            duration: duration,
            artworkData: nil,
            addedDate: addedDate,
            albumDirectory: albumDirectory,
            discNumber: discNumber,
            fingerprint: fingerprint,
            artworkKey: artworkKey,
            artworkBackdrop: artworkBackdrop,
            year: year,
            provenance: provenance
        )
    }

    private func prepare(_ sql: String, database db: OpaquePointer) throws -> OpaquePointer {
        var result: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &result, nil)
        guard status == SQLITE_OK, let result else {
            sqlite3_finalize(result)
            throw failure(db, code: status)
        }
        return result
    }

    private func execute(_ sql: String, database db: OpaquePointer) throws {
        let statement = try prepare(sql, database: db)
        defer { sqlite3_finalize(statement) }
        try finish(statement, database: db)
    }

    private func finish(_ statement: OpaquePointer, database db: OpaquePointer) throws {
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_ROW { continue }
            guard status == SQLITE_DONE else { throw failure(db, code: status) }
            break
        }
    }

    private func bindText(_ value: String, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        try check(sqlite3_bind_text(statement, index, value, -1, Self.transient), database: db)
    }

    private func bindOptionalText(_ value: String?, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        if let value {
            try bindText(value, at: index, to: statement, database: db)
        } else {
            try check(sqlite3_bind_null(statement, index), database: db)
        }
    }

    private func bindOptionalInt(_ value: Int?, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        if let value {
            try check(sqlite3_bind_int64(statement, index, Int64(value)), database: db)
        } else {
            try check(sqlite3_bind_null(statement, index), database: db)
        }
    }

    private func bindOptionalInt64(_ value: Int64?, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        if let value {
            try check(sqlite3_bind_int64(statement, index, value), database: db)
        } else {
            try check(sqlite3_bind_null(statement, index), database: db)
        }
    }

    private func bindOptionalDouble(_ value: Double?, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        if let value {
            try check(sqlite3_bind_double(statement, index, value), database: db)
        } else {
            try check(sqlite3_bind_null(statement, index), database: db)
        }
    }

    private func bindBlob(_ data: Data, at index: Int32, to statement: OpaquePointer, database db: OpaquePointer) throws {
        let status = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), Self.transient)
        }
        try check(status, database: db)
    }

    private func requiredText(_ statement: OpaquePointer, column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: pointer)
    }

    private func optionalText(_ statement: OpaquePointer, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: pointer)
    }

    private func optionalInt(_ statement: OpaquePointer, column: Int32) -> Int? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(statement, column))
    }

    private func optionalInt64(_ statement: OpaquePointer, column: Int32) -> Int64? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, column)
    }

    private func optionalDouble(_ statement: OpaquePointer, column: Int32) -> Double? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, column)
    }

    private func optionalBlob(_ statement: OpaquePointer, column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private func check(_ status: Int32, database db: OpaquePointer) throws {
        guard status == SQLITE_OK else { throw failure(db, code: status) }
    }

    private func failure(_ database: OpaquePointer?, code: Int32) -> StoreError {
        StoreError(code: code, message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open database")
    }
}
