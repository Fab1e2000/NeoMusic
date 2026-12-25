import Foundation
import SQLite3

actor NeteasePageCache {
    private static let databaseName = "content.sqlite"
    private static let touchThrottleInterval: TimeInterval = 60
    private static let protectedExactKeys: Set<String> = [
        "library",
        "feed",
        "subscriptions",
        "home-charts",
        "home-roaming",
        "home-followed",
        "home-new-songs",
        "style-categories",
        "recommendations"
    ]
    private static let protectedKeyPrefixes: [String] = [
        "daily:",
        "style-daily:"
    ]

    private static func isProtectedKey(_ key: String) -> Bool {
        if protectedExactKeys.contains(key) { return true }
        return protectedKeyPrefixes.contains { key.hasPrefix($0) }
    }
    private let directory: URL
    private let legacyDirectoryToDiscard: URL?
    private let capacity: Int
    private var connection: Connection?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var rowCount: Int?

    init(directory: URL, capacity: Int = 256, maxCapacity: Int = 256, legacyDirectoryToDiscard: URL? = nil) {
        self.directory = directory
        let upperBound = max(maxCapacity, 1)
        self.capacity = min(max(capacity, 1), upperBound)
        self.legacyDirectoryToDiscard = legacyDirectoryToDiscard
    }

    private static func isCorruptionCode(_ code: Int32) -> Bool {
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    private func resetCorruptedDatabase() {
        connection = nil
        rowCount = nil
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let url = directory.appendingPathComponent(Self.databaseName + suffix)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func withCorruptionRecovery<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let error as CacheError where Self.isCorruptionCode(error.code) {
            resetCorruptedDatabase()
            return try operation()
        }
    }

    func load<Value: Decodable & Sendable>(_ type: Value.Type, scope: String, key: String) throws -> Value? {
        try withCorruptionRecovery {
            try Task.checkCancellation()
            let conn = try openConnection()
            let query = try conn.loadStatement()
            var needsReset = true
            defer {
                if needsReset {
                    sqlite3_reset(query)
                    sqlite3_clear_bindings(query)
                }
            }
            try bind(scope, at: 1, to: query, database: conn.handle)
            try bind(key, at: 2, to: query, database: conn.handle)
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw failure(conn.handle, code: status) }
            let data = zeroCopyPayload(query, column: 0)
            let updatedAt = sqlite3_column_double(query, 1)
            try Task.checkCancellation()
            do {
                let value = try decoder.decode(type, from: data)
                try Task.checkCancellation()
                sqlite3_reset(query)
                sqlite3_clear_bindings(query)
                needsReset = false
                let now = Date().timeIntervalSince1970
                if !Self.isProtectedKey(key),
                   now - updatedAt >= Self.touchThrottleInterval,
                   let touch = try? conn.touchStatement() {
                    defer {
                        sqlite3_reset(touch)
                        sqlite3_clear_bindings(touch)
                    }
                    _ = sqlite3_bind_double(touch, 1, now)
                    try? bind(scope, at: 2, to: touch, database: conn.handle)
                    try? bind(key, at: 3, to: touch, database: conn.handle)
                    try? finish(touch, database: conn.handle)
                }
                return value
            } catch {
                if error is CancellationError { throw error }
                sqlite3_reset(query)
                sqlite3_clear_bindings(query)
                needsReset = false
                try remove(scope: scope, key: key)
                return nil
            }
        }
    }

    func loadRawBatch(scope: String, keys: [String]) throws -> [String: Data] {
        try withCorruptionRecovery {
            try loadRawBatchOnce(scope: scope, keys: keys)
        }
    }

    private func loadRawBatchOnce(scope: String, keys: [String]) throws -> [String: Data] {
        try Task.checkCancellation()
        guard !keys.isEmpty else { return [:] }
        let conn = try openConnection()
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        let sql = "SELECT cacheKey, payload FROM pageContent WHERE scope = ? AND cacheKey IN (\(placeholders))"
        let query = try statement(sql, database: conn.handle)
        defer { sqlite3_finalize(query) }
        try bind(scope, at: 1, to: query, database: conn.handle)
        for (idx, key) in keys.enumerated() {
            try bind(key, at: Int32(idx + 2), to: query, database: conn.handle)
        }
        var results: [String: Data] = Dictionary(minimumCapacity: keys.count)
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(query)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW, let keyBytes = sqlite3_column_text(query, 0) else {
                throw failure(conn.handle, code: status)
            }
            results[String(cString: keyBytes)] = payload(query, column: 1)
        }
        return results
    }

    func save<Value: Encodable & Sendable>(_ value: Value, scope: String, key: String) throws {
        try Task.checkCancellation()
        let data = try encoder.encode(value)
        try withCorruptionRecovery {
            try saveEncoded(data, scope: scope, key: key)
        }
    }

    private func saveEncoded(_ data: Data, scope: String, key: String) throws {
        try Task.checkCancellation()
        let conn = try openConnection()
        let database = conn.handle
        try execute("BEGIN IMMEDIATE", database: database)
        var committed = false
        defer { if !committed { try? execute("ROLLBACK", database: database) } }

        let now = Date().timeIntervalSince1970
        let update = try conn.updateStatement()
        var updatedExisting = false
        do {
            defer {
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
            }
            let blobStatus = data.withUnsafeBytes {
                sqlite3_bind_blob(update, 1, $0.baseAddress, Int32($0.count), transient)
            }
            try check(blobStatus, database: database)
            try check(sqlite3_bind_double(update, 2, now), database: database)
            try bind(scope, at: 3, to: update, database: database)
            try bind(key, at: 4, to: update, database: database)
            try finish(update, database: database)
            updatedExisting = sqlite3_changes(database) > 0
        }

        var insertedNew = false
        if !updatedExisting {
            let insert = try conn.insertStatement()
            defer {
                sqlite3_reset(insert)
                sqlite3_clear_bindings(insert)
            }
            try bind(scope, at: 1, to: insert, database: database)
            try bind(key, at: 2, to: insert, database: database)
            let blobStatus = data.withUnsafeBytes {
                sqlite3_bind_blob(insert, 3, $0.baseAddress, Int32($0.count), transient)
            }
            try check(blobStatus, database: database)
            try check(sqlite3_bind_double(insert, 4, now), database: database)
            try finish(insert, database: database)
            insertedNew = sqlite3_changes(database) > 0
        }

        let currentCount: Int
        if let known = rowCount {
            currentCount = insertedNew ? (known + 1) : known
        } else {
            currentCount = try queryRowCount(database: database)
        }
        let nextRowCount: Int
        if currentCount > capacity {
            let trim = try conn.trimStatement()
            defer {
                sqlite3_reset(trim)
                sqlite3_clear_bindings(trim)
            }
            try check(sqlite3_bind_int(trim, 1, Int32(capacity)), database: database)
            try finish(trim, database: database)
            let deleted = max(0, Int(sqlite3_changes(database)))
            nextRowCount = max(0, currentCount - deleted)
        } else {
            nextRowCount = currentCount
        }
        try Task.checkCancellation()
        try execute("COMMIT", database: database)
        committed = true
        rowCount = nextRowCount
    }

    func entries<Value: Decodable & Sendable>(_ type: Value.Type, scope: String, prefix: String) throws -> [String: Value] {
        try reduceEntries(type, scope: scope, prefix: prefix, into: [String: Value]()) { values, key, value in
            values[key] = value
            return true
        }
    }

    private static func prefixUpperBound(_ prefix: String) -> String? {
        var bytes = Array(prefix.utf8)
        while let last = bytes.popLast() {
            if last < 0xFF {
                bytes.append(last + 1)
                return String(decoding: bytes, as: UTF8.self)
            }
        }
        return nil
    }

    func reduceEntries<Value: Decodable & Sendable, Result: Sendable>(
        _ type: Value.Type, scope: String, prefix: String, into initial: Result,
        while shouldContinue: @Sendable (inout Result, String, Value) -> Bool
    ) throws -> Result {
        try withCorruptionRecovery {
            try reduceEntriesOnce(type, scope: scope, prefix: prefix, into: initial, while: shouldContinue)
        }
    }

    private func reduceEntriesOnce<Value: Decodable & Sendable, Result: Sendable>(
        _ type: Value.Type, scope: String, prefix: String, into initial: Result,
        while shouldContinue: @Sendable (inout Result, String, Value) -> Bool
    ) throws -> Result {
        try Task.checkCancellation()
        let database = try database()
        var result = initial
        var invalidKeys: [String] = []
        do {
            let query: OpaquePointer
            if prefix.isEmpty {
                query = try statement("SELECT cacheKey, payload FROM pageContent WHERE scope = ? ORDER BY cacheKey", database: database)
                try bind(scope, at: 1, to: query, database: database)
            } else if let upper = Self.prefixUpperBound(prefix) {
                query = try statement("""
                    SELECT cacheKey, payload FROM pageContent
                    WHERE scope = ? AND cacheKey >= ? AND cacheKey < ?
                    ORDER BY cacheKey
                    """, database: database)
                try bind(scope, at: 1, to: query, database: database)
                try bind(prefix, at: 2, to: query, database: database)
                try bind(upper, at: 3, to: query, database: database)
            } else {
                query = try statement("""
                    SELECT cacheKey, payload FROM pageContent
                    WHERE scope = ? AND cacheKey >= ?
                    ORDER BY cacheKey
                    """, database: database)
                try bind(scope, at: 1, to: query, database: database)
                try bind(prefix, at: 2, to: query, database: database)
            }
            defer { sqlite3_finalize(query) }
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(query)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let keyBytes = sqlite3_column_text(query, 0) else {
                    throw failure(database, code: status)
                }
                let key = String(cString: keyBytes)
                do {
                    let value = try decoder.decode(type, from: zeroCopyPayload(query, column: 1))
                    if !shouldContinue(&result, key, value) { break }
                } catch {
                    if error is CancellationError { throw error }
                    invalidKeys.append(key)
                }
            }
        }
        try Task.checkCancellation()
        for key in invalidKeys { try remove(scope: scope, key: key) }
        return result
    }

    func remove(scope: String, key: String) throws {
        try withCorruptionRecovery {
            try removeOnce(scope: scope, key: key)
        }
    }

    private func removeOnce(scope: String, key: String) throws {
        try Task.checkCancellation()
        let conn = try openConnection()
        let deletion = try conn.removeStatement()
        defer {
            sqlite3_reset(deletion)
            sqlite3_clear_bindings(deletion)
        }
        try bind(scope, at: 1, to: deletion, database: conn.handle)
        try bind(key, at: 2, to: deletion, database: conn.handle)
        try finish(deletion, database: conn.handle)
        if sqlite3_changes(conn.handle) > 0, let known = rowCount {
            rowCount = max(0, known - 1)
        }
    }

    func removeAll(scope: String) throws {
        try withCorruptionRecovery {
            try removeAllOnce(scope: scope)
        }
    }

    private func removeAllOnce(scope: String) throws {
        try Task.checkCancellation()
        let conn = try openConnection()
        let deletion = try conn.removeAllStatement()
        defer {
            sqlite3_reset(deletion)
            sqlite3_clear_bindings(deletion)
        }
        try bind(scope, at: 1, to: deletion, database: conn.handle)
        try finish(deletion, database: conn.handle)
        rowCount = nil
    }

    private func queryRowCount(database: OpaquePointer) throws -> Int {
        let query = try statement("SELECT COUNT(*) FROM pageContent", database: database)
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(query, 0))
    }

    private func database() throws -> OpaquePointer {
        try openConnection().handle
    }

    private func openConnection() throws -> Connection {
        if let connection { return connection }
        try Task.checkCancellation()
        try AppStoragePaths.prepareCacheDirectory(directory)
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(directory.appendingPathComponent(Self.databaseName).path, &handle,
                                     SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard status == SQLITE_OK, let handle else {
            let error = failure(handle, code: status)
            sqlite3_close_v2(handle)
            throw error
        }
        let opened = Connection(handle: handle)
        try check(sqlite3_busy_timeout(handle, 1_000), database: handle)
        try? execute("PRAGMA journal_mode = WAL", database: handle)
        try? execute("PRAGMA synchronous = NORMAL", database: handle)
        try? execute("PRAGMA temp_store = MEMORY", database: handle)
        try? execute("PRAGMA cache_size = -4000", database: handle)
        try execute("""
            CREATE TABLE IF NOT EXISTS pageContent (
                scope TEXT NOT NULL,
                cacheKey TEXT NOT NULL,
                payload BLOB NOT NULL,
                updatedAt DOUBLE NOT NULL,
                PRIMARY KEY (scope, cacheKey)
            )
            """, database: handle)
        try execute("CREATE INDEX IF NOT EXISTS idx_pageContent_updatedAt ON pageContent(updatedAt)", database: handle)
        connection = opened
        if let legacyDirectoryToDiscard,
           legacyDirectoryToDiscard.resolvingSymlinksInPath().standardizedFileURL != directory.resolvingSymlinksInPath().standardizedFileURL {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let file = legacyDirectoryToDiscard.appendingPathComponent(Self.databaseName + suffix)
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
        return opened
    }

    private func statement(_ sql: String, database: OpaquePointer) throws -> OpaquePointer {
        var result: OpaquePointer?
        let status = sqlite3_prepare_v2(database, sql, -1, &result, nil)
        guard status == SQLITE_OK, let result else {
            sqlite3_finalize(result)
            throw failure(database, code: status)
        }
        return result
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer, database: OpaquePointer) throws {
        try check(sqlite3_bind_text(statement, index, value, -1, transient), database: database)
    }

    private func payload(_ statement: OpaquePointer, column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    private func zeroCopyPayload(_ statement: OpaquePointer, column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes),
                    count: Int(sqlite3_column_bytes(statement, column)), deallocator: .none)
    }

    private func finish(_ statement: OpaquePointer, database: OpaquePointer) throws {
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_ROW { continue }
            guard status == SQLITE_DONE else { throw failure(database, code: status) }
            break
        }
    }

    private func execute(_ sql: String, database: OpaquePointer) throws {
        let query = try statement(sql, database: database)
        defer { sqlite3_finalize(query) }
        try finish(query, database: database)
    }

    private func check(_ status: Int32, database: OpaquePointer) throws {
        guard status == SQLITE_OK else { throw failure(database, code: status) }
    }

    private func failure(_ database: OpaquePointer?, code: Int32) -> CacheError {
        CacheError(code: code, message: database.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open cache")
    }

    private struct CacheError: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { "页面缓存读写失败（\(code)）：\(message)" }
    }

    private final class Connection {
        let handle: OpaquePointer
        private var cachedLoad: OpaquePointer?
        private var cachedTouch: OpaquePointer?
        private var cachedUpdate: OpaquePointer?
        private var cachedInsert: OpaquePointer?
        private var cachedTrim: OpaquePointer?
        private var cachedRemove: OpaquePointer?
        private var cachedRemoveAll: OpaquePointer?

        init(handle: OpaquePointer) { self.handle = handle }

        private func preparePersistent(_ sql: String, slot: inout OpaquePointer?) throws -> OpaquePointer {
            if let existing = slot { return existing }
            var stmt: OpaquePointer?
            let status = sqlite3_prepare_v3(handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &stmt, nil)
            guard status == SQLITE_OK, let stmt else {
                sqlite3_finalize(stmt)
                throw CacheError(code: status, message: String(cString: sqlite3_errmsg(handle)))
            }
            slot = stmt
            return stmt
        }

        func loadStatement() throws -> OpaquePointer {
            try preparePersistent("SELECT payload, updatedAt FROM pageContent WHERE scope = ? AND cacheKey = ?", slot: &cachedLoad)
        }

        func touchStatement() throws -> OpaquePointer {
            try preparePersistent("UPDATE pageContent SET updatedAt = ? WHERE scope = ? AND cacheKey = ?", slot: &cachedTouch)
        }

        func updateStatement() throws -> OpaquePointer {
            try preparePersistent("""
                UPDATE pageContent SET payload = ?, updatedAt = ?
                WHERE scope = ? AND cacheKey = ?
                """, slot: &cachedUpdate)
        }

        func insertStatement() throws -> OpaquePointer {
            try preparePersistent("""
                INSERT OR IGNORE INTO pageContent (scope, cacheKey, payload, updatedAt)
                VALUES (?, ?, ?, ?)
                """, slot: &cachedInsert)
        }

        func trimStatement() throws -> OpaquePointer {
            try preparePersistent("""
                DELETE FROM pageContent
                WHERE cacheKey NOT IN (
                    'library', 'feed', 'subscriptions', 'home-charts',
                    'home-roaming', 'home-followed', 'home-new-songs',
                    'style-categories', 'recommendations'
                )
                AND cacheKey NOT LIKE 'daily:%'
                AND cacheKey NOT LIKE 'style-daily:%'
                AND rowid NOT IN (
                    SELECT rowid FROM pageContent ORDER BY updatedAt DESC, rowid DESC LIMIT ?
                )
                """, slot: &cachedTrim)
        }

        func removeStatement() throws -> OpaquePointer {
            try preparePersistent("DELETE FROM pageContent WHERE scope = ? AND cacheKey = ?", slot: &cachedRemove)
        }

        func removeAllStatement() throws -> OpaquePointer {
            try preparePersistent("DELETE FROM pageContent WHERE scope = ?", slot: &cachedRemoveAll)
        }

        deinit {
            if let s = cachedLoad { sqlite3_finalize(s) }
            if let s = cachedTouch { sqlite3_finalize(s) }
            if let s = cachedUpdate { sqlite3_finalize(s) }
            if let s = cachedInsert { sqlite3_finalize(s) }
            if let s = cachedTrim { sqlite3_finalize(s) }
            if let s = cachedRemove { sqlite3_finalize(s) }
            if let s = cachedRemoveAll { sqlite3_finalize(s) }
            sqlite3_close_v2(handle)
        }
    }
}
