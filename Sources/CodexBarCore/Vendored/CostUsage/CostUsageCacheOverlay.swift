import Foundation
#if canImport(SQLite3)
import SQLite3

/// File records updated since the last complete snapshot. SQLite publishes the scan header and
/// its file edits together. The snapshot's identity keeps old edits separate from a replacement.
enum CostUsageCacheOverlay {
    private struct Database {
        let handle: OpaquePointer

        func execute(_ sql: String) throws {
            guard sqlite3_exec(self.handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.database }
        }

        func statement<T>(_ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(self.handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else { throw Failure.database }
            defer { sqlite3_finalize(statement) }
            return try work(statement)
        }
    }

    enum Failure: Error { case database, staleSnapshot, busy }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func open<T>(
        _ url: URL, flags: Int32, _ work: (Database) throws -> T) throws -> T
    {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let handle else { throw Failure.database }
        sqlite3_busy_timeout(handle, 1_000)
        do {
            return try work(Database(handle: handle))
        } catch Failure.database {
            switch sqlite3_errcode(handle) {
            case SQLITE_BUSY, SQLITE_LOCKED: throw Failure.busy
            default: throw Failure.database
            }
        }
    }

    private static func run(_ statement: OpaquePointer) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Failure.database }
    }

    private static func bind(_ text: String, at index: Int32, in statement: OpaquePointer) throws {
        guard sqlite3_bind_text(statement, index, text, -1, Self.transient) == SQLITE_OK else {
            throw Failure.database
        }
    }

    private static func bind(_ data: Data?, at index: Int32, in statement: OpaquePointer) throws {
        let result: Int32 = if let data {
            data.isEmpty ? sqlite3_bind_zeroblob(statement, index, 0) : data.withUnsafeBytes {
                sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), Self.transient)
            }
        } else {
            sqlite3_bind_null(statement, index)
        }
        guard result == SQLITE_OK else { throw Failure.database }
    }

    private static func data(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let length = Int(sqlite3_column_bytes(statement, column))
        guard length > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: length)
    }

    private static func snapshotID(_ database: Database) throws -> String? {
        try database.statement("SELECT snapshot FROM scan WHERE id = 1") { statement in
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let snapshot = sqlite3_column_text(statement, 0) else { throw Failure.database }
                return String(cString: snapshot)
            case SQLITE_DONE:
                return nil
            default:
                throw Failure.database
            }
        }
    }

    static func read(url: URL, snapshot: String, cache: inout CostUsageCache) throws {
        try Self.open(url, flags: SQLITE_OPEN_READONLY) { database in
            try database.execute("BEGIN")
            guard try Self.snapshotID(database) == snapshot else { return }
            let decoder = JSONDecoder()
            var updated = try database.statement("SELECT header FROM scan WHERE id = 1") { statement in
                guard sqlite3_step(statement) == SQLITE_ROW, let data = Self.data(statement, 0)
                else { throw Failure.database }
                return try decoder.decode(CostUsageCache.self, from: data)
            }
            updated.files = cache.files
            try database.statement("SELECT path, usage, identifiers FROM files") { statement in
                var result = sqlite3_step(statement)
                while result == SQLITE_ROW {
                    try autoreleasepool {
                        guard let path = sqlite3_column_text(statement, 0) else { throw Failure.database }
                        let key = String(cString: path)
                        if let data = Self.data(statement, 1) {
                            decoder.userInfo[.claudeIdentifierArena] = Self.data(statement, 2)
                            updated.files[key] = try decoder.decode(CostUsageFileUsage.self, from: data)
                        } else {
                            updated.files.removeValue(forKey: key)
                        }
                    }
                    result = sqlite3_step(statement)
                }
                guard result == SQLITE_DONE else { throw Failure.database }
            }
            cache = updated
        }
    }

    static func write(
        url: URL, snapshot: String, cache: CostUsageCache, paths: Set<String>,
        checkRevision: () -> Bool) throws
    {
        try Self.open(url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { database in
            // Keep each update atomic on disk and its journal tied to this snapshot.
            try database.execute("PRAGMA journal_mode = DELETE")
            try database.execute("PRAGMA synchronous = FULL")
            try database.execute("BEGIN IMMEDIATE")
            guard checkRevision() else { throw Failure.staleSnapshot }
            try database.execute("CREATE TABLE IF NOT EXISTS scan (id INTEGER PRIMARY KEY, snapshot TEXT, header BLOB)")
            try database.execute("CREATE TABLE IF NOT EXISTS files (path TEXT PRIMARY KEY, usage BLOB, identifiers BLOB)")
            if try Self.snapshotID(database) != snapshot {
                try database.execute("DELETE FROM files")
            }
            let encoder = JSONEncoder()
            var header = cache
            header.files = [:]
            try database.statement("INSERT OR REPLACE INTO scan VALUES (1, ?, ?)") { statement in
                try Self.bind(snapshot, at: 1, in: statement)
                try Self.bind(encoder.encode(header), at: 2, in: statement)
                try Self.run(statement)
            }
            try database.statement("INSERT OR REPLACE INTO files VALUES (?, ?, ?)") { statement in
                for path in paths {
                    try autoreleasepool {
                        try Self.bind(path, at: 1, in: statement)
                        if let usage = cache.files[path] {
                            let identifiers = usage.claudeRows?.identifierBytes
                            encoder.userInfo[.claudeIdentifierOffset] = identifiers.map { _ in 0 }
                            try Self.bind(encoder.encode(usage), at: 2, in: statement)
                            try Self.bind(identifiers, at: 3, in: statement)
                        } else {
                            try Self.bind(nil as Data?, at: 2, in: statement)
                            try Self.bind(nil as Data?, at: 3, in: statement)
                        }
                        try Self.run(statement)
                        sqlite3_reset(statement)
                    }
                }
            }
            try database.execute("COMMIT")
        }
    }
}
#endif
