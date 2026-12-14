import Foundation
import SQLite3

public struct FileCursor: Sendable {
    public let path: String
    public var inode: Int64
    public var byteOffset: Int64
    public var lastStepIdx: Int64
    public var lastGenIdx: Int64
    public var mtimeNs: Int64
    public var prunedThroughDay: String

    public init(
        path: String,
        inode: Int64,
        byteOffset: Int64,
        lastStepIdx: Int64,
        lastGenIdx: Int64,
        mtimeNs: Int64,
        prunedThroughDay: String = ""
    ) {
        self.path = path
        self.inode = inode
        self.byteOffset = byteOffset
        self.lastStepIdx = lastStepIdx
        self.lastGenIdx = lastGenIdx
        self.mtimeNs = mtimeNs
        self.prunedThroughDay = prunedThroughDay
    }
}

public struct UsageRecord: Sendable {
    public let dedupeKey: String
    public let day: String // YYYY-MM-DD (local)
    public let hour: Int
    public let provider: String
    public let source: String
    public let model: String
    public let project: String
    public let sessionId: String
    public let inputTokens: Int64
    public let outputTokens: Int64
    public let cacheReadTokens: Int64
    public let cacheCreateTokens: Int64
    public let costUSD: Double
    public let cacheSavedUSD: Double
    public let isEstimated: Bool
}

public struct BatchSpendDelta: Sendable, Equatable {
    public var costUSD: Double = 0
    public var tokens: Int64 = 0
    public var cacheSavedUSD: Double = 0
    public var turns: Int64 = 0
    public var byProvider: [ProviderKind: Double] = [:]
    public var byProject: [String: Double] = [:]
    public var byModel: [String: Double] = [:]

    public init(
        costUSD: Double = 0,
        tokens: Int64 = 0,
        cacheSavedUSD: Double = 0,
        turns: Int64 = 0,
        byProvider: [ProviderKind: Double] = [:],
        byProject: [String: Double] = [:],
        byModel: [String: Double] = [:]
    ) {
        self.costUSD = costUSD
        self.tokens = tokens
        self.cacheSavedUSD = cacheSavedUSD
        self.turns = turns
        self.byProvider = byProvider
        self.byProject = byProject
        self.byModel = byModel
    }

    public var isEmpty: Bool {
        costUSD <= 0 && tokens <= 0 && turns <= 0
    }

    public mutating func merge(_ other: BatchSpendDelta) {
        costUSD += other.costUSD
        tokens += other.tokens
        cacheSavedUSD += other.cacheSavedUSD
        turns += other.turns
        for (provider, value) in other.byProvider {
            byProvider[provider, default: 0] += value
        }
        for (project, value) in other.byProject {
            byProject[project, default: 0] += value
        }
        for (model, value) in other.byModel {
            byModel[model, default: 0] += value
        }
    }

    public func toSpendDeltaEvent(timestamp: Date = Date()) -> SpendDeltaEvent? {
        guard !isEmpty else { return nil }
        let topProvider = byProvider
            .filter { $0.value > 0 }
            .max(by: { a, b in
                if a.value == b.value { return a.key.rawValue > b.key.rawValue }
                return a.value < b.value
            })?.key
            ?? byProvider.keys.sorted(by: { $0.rawValue < $1.rawValue }).first
        let topProject = byProject
            .filter { $0.value > 0 && !$0.key.isEmpty }
            .max(by: { a, b in
                if a.value == b.value { return a.key > b.key }
                return a.value < b.value
            })?.key
            ?? byProject.keys.filter { !$0.isEmpty }.sorted().first
        let topModel = byModel
            .filter { $0.value > 0 && !$0.key.isEmpty }
            .max(by: { a, b in
                if a.value == b.value { return a.key > b.key }
                return a.value < b.value
            })?.key
            ?? byModel.keys.filter { !$0.isEmpty }.sorted().first

        return SpendDeltaEvent(
            timestamp: timestamp,
            costUSD: costUSD,
            tokens: tokens,
            cacheSavedUSD: cacheSavedUSD,
            turns: turns,
            byProvider: byProvider,
            byProject: byProject,
            topProvider: topProvider,
            topProject: topProject,
            topModel: topModel,
            isPreview: false
        )
    }
}

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local incremental SQLite rollup store (`usage_rollup.sqlite`).
/// All operations run serialized inside `UsageEngine` actor.
public final class RollupStore: @unchecked Sendable {
    private static let currentSchemaVersion: Int32 = 3
    private static let pricingFingerprintMetaKey = "pricing_fingerprint"

    private var db: OpaquePointer?
    public let dbURL: URL
    public private(set) var didResetForPricingChange: Bool = false

    public init(dbURL: URL, pricingFingerprint: String = PricingCatalog.currentFingerprint) throws {
        self.dbURL = dbURL
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try openAndMigrate(pricingFingerprint: pricingFingerprint)
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    private func readUserVersion() throws -> Int32 {
        guard let db else {
            throw NSError(domain: "RollupStore", code: Int(SQLITE_MISUSE), userInfo: [NSLocalizedDescriptionKey: "Database handle is nil"])
        }
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let s = stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(prepRC), userInfo: [NSLocalizedDescriptionKey: "PRAGMA user_version prepare failed: \(msg)"])
        }
        defer { sqlite3_finalize(s) }
        let stepRC = sqlite3_step(s)
        guard stepRC == SQLITE_ROW else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(stepRC), userInfo: [NSLocalizedDescriptionKey: "PRAGMA user_version step failed: \(msg)"])
        }
        return sqlite3_column_int(s, 0)
    }

    private func openAndMigrate(pricingFingerprint: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(
            dbURL.path,
            &handle,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Failed to open rollup SQLite"])
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 3000)

        try exec("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        """)

        let ddl = """
        CREATE TABLE IF NOT EXISTS rollup_meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS file_cursors (
            path TEXT PRIMARY KEY,
            inode INTEGER NOT NULL DEFAULT 0,
            byte_offset INTEGER NOT NULL DEFAULT 0,
            last_step_idx INTEGER NOT NULL DEFAULT -1,
            last_gen_idx INTEGER NOT NULL DEFAULT -1,
            mtime_ns INTEGER NOT NULL DEFAULT 0,
            pruned_through_day TEXT NOT NULL DEFAULT ''
        );

        CREATE TABLE IF NOT EXISTS dedupe_state (
            dedupe_key TEXT PRIMARY KEY,
            input_tok INTEGER NOT NULL DEFAULT 0,
            output_tok INTEGER NOT NULL DEFAULT 0,
            cache_read INTEGER NOT NULL DEFAULT 0,
            cache_create INTEGER NOT NULL DEFAULT 0,
            cost_usd REAL NOT NULL DEFAULT 0,
            cache_saved REAL NOT NULL DEFAULT 0,
            is_estimated INTEGER NOT NULL DEFAULT 0,
            day TEXT NOT NULL DEFAULT '',
            hour INTEGER NOT NULL DEFAULT 0,
            provider TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL DEFAULT '',
            model TEXT NOT NULL DEFAULT '',
            project TEXT NOT NULL DEFAULT '',
            session_id TEXT NOT NULL DEFAULT '',
            cursor_path TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_dedupe_project_session ON dedupe_state(project, session_id);
        CREATE INDEX IF NOT EXISTS idx_dedupe_day ON dedupe_state(day);
        CREATE INDEX IF NOT EXISTS idx_dedupe_cursor_path ON dedupe_state(cursor_path);

        CREATE TABLE IF NOT EXISTS hourly_cube (
            day TEXT NOT NULL,
            hour INTEGER NOT NULL,
            provider TEXT NOT NULL,
            source TEXT NOT NULL,
            model TEXT NOT NULL,
            project TEXT NOT NULL,
            input_tok INTEGER NOT NULL DEFAULT 0,
            output_tok INTEGER NOT NULL DEFAULT 0,
            cache_read INTEGER NOT NULL DEFAULT 0,
            cache_create INTEGER NOT NULL DEFAULT 0,
            cost_usd REAL NOT NULL DEFAULT 0,
            cache_saved REAL NOT NULL DEFAULT 0,
            is_estimated INTEGER NOT NULL DEFAULT 0,
            turns INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (day, hour, provider, source, model, project)
        );
        CREATE INDEX IF NOT EXISTS idx_cube_day ON hourly_cube(day);
        CREATE INDEX IF NOT EXISTS idx_cube_provider_day ON hourly_cube(provider, day);
        CREATE INDEX IF NOT EXISTS idx_cube_project_day ON hourly_cube(project, day);

        CREATE TABLE IF NOT EXISTS day_sessions (
            day TEXT NOT NULL,
            session_id TEXT NOT NULL,
            provider TEXT NOT NULL,
            project TEXT NOT NULL,
            PRIMARY KEY (day, session_id)
        );
        CREATE INDEX IF NOT EXISTS idx_sessions_day ON day_sessions(day);
        CREATE INDEX IF NOT EXISTS idx_sessions_project_day ON day_sessions(project, day);
        CREATE INDEX IF NOT EXISTS idx_sessions_session_id ON day_sessions(session_id);
        """

        try exec("BEGIN IMMEDIATE;")
        do {
            let existingVersion = try readUserVersion()
            if existingVersion < Self.currentSchemaVersion {
                // One-time clean rebuild when migrating from v0/v1 so stale attributions/models re-index cleanly.
                try exec("""
                DROP TABLE IF EXISTS file_cursors;
                DROP TABLE IF EXISTS dedupe_state;
                DROP TABLE IF EXISTS hourly_cube;
                DROP TABLE IF EXISTS day_sessions;
                """)
            }

            // Add incremental v3 columns before index creation when upgrading an existing v3 database
            if existingVersion >= Self.currentSchemaVersion {
                try ensureColumnExists(table: "file_cursors", column: "pruned_through_day", definition: "TEXT NOT NULL DEFAULT ''")
                try ensureColumnExists(table: "dedupe_state", column: "cursor_path", definition: "TEXT NOT NULL DEFAULT ''")
            }

            try exec(ddl)

            if existingVersion < Self.currentSchemaVersion {
                try exec("PRAGMA user_version = \(Self.currentSchemaVersion);")
            }

            // Ensure cached costs never mix stale catalog rates with updated rates or overrides
            let storedFingerprint = try readMetaValueLocked(forKey: Self.pricingFingerprintMetaKey)
            if let storedFingerprint {
                if storedFingerprint != pricingFingerprint {
                    try wipeRollupDataTablesLocked()
                    try writeMetaValueLocked(pricingFingerprint, forKey: Self.pricingFingerprintMetaKey)
                    self.didResetForPricingChange = true
                }
            } else {
                // First open with rollup_meta: preserve existing v3 rows if built-in rates match and no overrides differ
                if try hasAnyRollupRowsLocked(), pricingFingerprint != PricingCatalog.builtInCatalogFingerprint {
                    try wipeRollupDataTablesLocked()
                    self.didResetForPricingChange = true
                }
                try writeMetaValueLocked(pricingFingerprint, forKey: Self.pricingFingerprintMetaKey)
            }

            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func ensureColumnExists(table: String, column: String, definition: String) throws {
        guard let db else { return }
        var stmt: OpaquePointer?
        let checkTableRC = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?;", -1, &stmt, nil)
        guard checkTableRC == SQLITE_OK, let ts = stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return
        }
        sqlite3_bind_text(ts, 1, table, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        let tableExists = (sqlite3_step(ts) == SQLITE_ROW)
        sqlite3_finalize(ts)
        guard tableExists else { return }

        var infoStmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &infoStmt, nil)
        guard rc == SQLITE_OK, let s = infoStmt else {
            if let infoStmt { sqlite3_finalize(infoStmt) }
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "table_info(\(table)) failed: \(msg)"])
        }
        var exists = false
        while sqlite3_step(s) == SQLITE_ROW {
            if let c = sqlite3_column_text(s, 1), String(cString: c) == column {
                exists = true
                break
            }
        }
        sqlite3_finalize(s)
        if !exists {
            try exec("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
        }
    }

    private func readMetaValueLocked(forKey key: String) throws -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "SELECT value FROM rollup_meta WHERE key = ?;", -1, &stmt, nil)
        guard rc == SQLITE_OK, let s = stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "readMeta prepare failed: \(msg)"])
        }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, key, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        let stepRC = sqlite3_step(s)
        if stepRC == SQLITE_ROW {
            return sqlite3_column_text(s, 0).map { String(cString: $0) }
        } else if stepRC == SQLITE_DONE {
            return nil
        } else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(stepRC), userInfo: [NSLocalizedDescriptionKey: "readMeta step failed: \(msg)"])
        }
    }

    private func writeMetaValueLocked(_ value: String, forKey key: String) throws {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO rollup_meta(key, value) VALUES(?, ?)
        ON CONFLICT(key) DO UPDATE SET value = excluded.value;
        """
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let s = stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "writeMeta prepare failed: \(msg)"])
        }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_text(s, 1, key, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(s, 2, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        let stepRC = sqlite3_step(s)
        guard stepRC == SQLITE_DONE else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(stepRC), userInfo: [NSLocalizedDescriptionKey: "writeMeta step failed: \(msg)"])
        }
    }

    private func hasAnyRollupRowsLocked() throws -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "SELECT 1 FROM hourly_cube LIMIT 1;", -1, &stmt, nil)
        guard rc == SQLITE_OK, let s = stmt else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "hasAnyRollupRows failed: \(msg)"])
        }
        defer { sqlite3_finalize(s) }
        return sqlite3_step(s) == SQLITE_ROW
    }

    private func wipeRollupDataTablesLocked() throws {
        try exec("""
        DELETE FROM file_cursors;
        DELETE FROM dedupe_state;
        DELETE FROM hourly_cube;
        DELETE FROM day_sessions;
        """)
    }

    public func storedPricingFingerprint() -> String? {
        try? readMetaValueLocked(forKey: Self.pricingFingerprintMetaKey)
    }

    /// Atomically checks whether `fingerprint` differs from the stored pricing fingerprint.
    /// If changed, clears all rollup tables and stores the new fingerprint, returning `true` so caller re-indexes.
    @discardableResult
    public func syncPricingFingerprint(_ fingerprint: String) throws -> Bool {
        guard db != nil else { return false }
        try exec("BEGIN IMMEDIATE;")
        do {
            let stored = try readMetaValueLocked(forKey: Self.pricingFingerprintMetaKey)
            guard stored != fingerprint else {
                try exec("COMMIT;")
                return false
            }
            try wipeRollupDataTablesLocked()
            try writeMetaValueLocked(fingerprint, forKey: Self.pricingFingerprintMetaKey)
            self.didResetForPricingChange = true
            try exec("COMMIT;")
            return true
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func resetAll() throws {
        guard db != nil else { return }
        try exec("BEGIN IMMEDIATE;")
        do {
            try exec("""
            DELETE FROM file_cursors;
            DELETE FROM dedupe_state;
            DELETE FROM hourly_cube;
            DELETE FROM day_sessions;
            """)
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func cursor(for path: String) -> FileCursor? {
        guard let db else { return nil }
        let sql = "SELECT inode, byte_offset, last_step_idx, last_gen_idx, mtime_ns, pruned_through_day FROM file_cursors WHERE path = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let prunedDay = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
        return FileCursor(
            path: path,
            inode: sqlite3_column_int64(stmt, 0),
            byteOffset: sqlite3_column_int64(stmt, 1),
            lastStepIdx: sqlite3_column_int64(stmt, 2),
            lastGenIdx: sqlite3_column_int64(stmt, 3),
            mtimeNs: sqlite3_column_int64(stmt, 4),
            prunedThroughDay: prunedDay
        )
    }

    @discardableResult
    public func saveBatch(records: [UsageRecord], cursor: FileCursor) throws -> BatchSpendDelta {
        guard let db else { return BatchSpendDelta() }
        var batchDelta = BatchSpendDelta()

        try exec("BEGIN IMMEDIATE;")
        do {
            // Inspect existing cursor inside the write transaction to guard against double-counting
            // if a cold file whose historical dedupe_state was compacted is later re-read (e.g. cp -R / rsync inode change, even across multiple flushes).
            let prevCursor = self.cursor(for: cursor.path)
            let prevPrunedThroughDay = prevCursor?.prunedThroughDay ?? ""

            let selectDedupeSQL = """
            SELECT input_tok, output_tok, cache_read, cache_create, cost_usd, cache_saved, is_estimated,
                   day, hour, provider, source, model, project, session_id
            FROM dedupe_state
            WHERE dedupe_key = ?
            """
            let upsertDedupeSQL = """
            INSERT INTO dedupe_state(
                dedupe_key, input_tok, output_tok, cache_read, cache_create, cost_usd, cache_saved, is_estimated,
                day, hour, provider, source, model, project, session_id, cursor_path
            )
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(dedupe_key) DO UPDATE SET
                input_tok = excluded.input_tok,
                output_tok = excluded.output_tok,
                cache_read = excluded.cache_read,
                cache_create = excluded.cache_create,
                cost_usd = excluded.cost_usd,
                cache_saved = excluded.cache_saved,
                is_estimated = excluded.is_estimated,
                day = excluded.day,
                hour = excluded.hour,
                provider = excluded.provider,
                source = excluded.source,
                model = excluded.model,
                project = excluded.project,
                session_id = excluded.session_id,
                cursor_path = CASE WHEN excluded.cursor_path != '' THEN excluded.cursor_path ELSE dedupe_state.cursor_path END
            """
            let upsertCubeSQL = """
            INSERT INTO hourly_cube(day, hour, provider, source, model, project, input_tok, output_tok, cache_read, cache_create, cost_usd, cache_saved, is_estimated, turns)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, hour, provider, source, model, project) DO UPDATE SET
                input_tok = input_tok + excluded.input_tok,
                output_tok = output_tok + excluded.output_tok,
                cache_read = cache_read + excluded.cache_read,
                cache_create = cache_create + excluded.cache_create,
                cost_usd = cost_usd + excluded.cost_usd,
                cache_saved = cache_saved + excluded.cache_saved,
                is_estimated = MAX(is_estimated, excluded.is_estimated),
                turns = turns + excluded.turns
            """
            let subtractCubeSQL = """
            UPDATE hourly_cube
            SET input_tok = MAX(0, input_tok - ?),
                output_tok = MAX(0, output_tok - ?),
                cache_read = MAX(0, cache_read - ?),
                cache_create = MAX(0, cache_create - ?),
                cost_usd = CASE WHEN (cost_usd - ?) < 1e-9 THEN 0.0 ELSE (cost_usd - ?) END,
                cache_saved = CASE WHEN (cache_saved - ?) < 1e-9 THEN 0.0 ELSE (cache_saved - ?) END,
                turns = MAX(0, turns - ?)
            WHERE day = ? AND hour = ? AND provider = ? AND source = ? AND model = ? AND project = ?
            """
            let cleanupZeroCubeSQL = """
            DELETE FROM hourly_cube
            WHERE day = ? AND hour = ? AND provider = ? AND source = ? AND model = ? AND project = ?
              AND turns <= 0 AND input_tok <= 0 AND output_tok <= 0
              AND cache_read <= 0 AND cache_create <= 0 AND cost_usd <= 1e-7
            """
            let upsertSessionSQL = """
            INSERT INTO day_sessions(day, session_id, provider, project)
            VALUES(?, ?, ?, ?)
            ON CONFLICT(day, session_id) DO UPDATE SET
                project = CASE
                    WHEN day_sessions.project = 'general' AND excluded.project != 'general' AND excluded.project != ''
                    THEN excluded.project
                    ELSE day_sessions.project
                END
            """
            let upsertCursorSQL = """
            INSERT INTO file_cursors(path, inode, byte_offset, last_step_idx, last_gen_idx, mtime_ns, pruned_through_day)
            VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                inode = excluded.inode,
                byte_offset = excluded.byte_offset,
                last_step_idx = excluded.last_step_idx,
                last_gen_idx = excluded.last_gen_idx,
                mtime_ns = excluded.mtime_ns,
                pruned_through_day = CASE
                    WHEN excluded.pruned_through_day != '' AND excluded.pruned_through_day > file_cursors.pruned_through_day
                    THEN excluded.pruned_through_day
                    ELSE file_cursors.pruned_through_day
                END
            """

            var selStmt: OpaquePointer?
            var dedStmt: OpaquePointer?
            var cubeStmt: OpaquePointer?
            var subCubeStmt: OpaquePointer?
            var cleanCubeStmt: OpaquePointer?
            var sesStmt: OpaquePointer?
            var curStmt: OpaquePointer?
            defer {
                sqlite3_finalize(selStmt)
                sqlite3_finalize(dedStmt)
                sqlite3_finalize(cubeStmt)
                sqlite3_finalize(subCubeStmt)
                sqlite3_finalize(cleanCubeStmt)
                sqlite3_finalize(sesStmt)
                sqlite3_finalize(curStmt)
            }

            func prepare(_ sql: String, into out: inout OpaquePointer?) throws {
                let rc = sqlite3_prepare_v2(db, sql, -1, &out, nil)
                guard rc == SQLITE_OK else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "prepare failed: \(msg)"])
                }
            }
            func stepDone(_ stmt: OpaquePointer?, label: String) throws {
                let rc = sqlite3_step(stmt)
                guard rc == SQLITE_DONE else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "\(label) failed: \(msg)"])
                }
            }

            try prepare(selectDedupeSQL, into: &selStmt)
            try prepare(upsertDedupeSQL, into: &dedStmt)
            try prepare(upsertCubeSQL, into: &cubeStmt)
            try prepare(subtractCubeSQL, into: &subCubeStmt)
            try prepare(cleanupZeroCubeSQL, into: &cleanCubeStmt)
            try prepare(upsertSessionSQL, into: &sesStmt)
            try prepare(upsertCursorSQL, into: &curStmt)

            for r in records {
                // 1. Lookup existing dedupe state + original bucket coordinates
                var oldIn: Int64 = 0, oldOut: Int64 = 0, oldCR: Int64 = 0, oldCC: Int64 = 0
                var oldCost = 0.0, oldSaved = 0.0
                var oldEst: Int32 = 0
                var oldDay = r.day
                var oldHour = r.hour
                var oldProvider = r.provider
                var oldSource = r.source
                var oldModel = r.model
                var oldProject = r.project
                var oldSessionId = r.sessionId
                var existed = false

                sqlite3_reset(selStmt)
                sqlite3_bind_text(selStmt, 1, r.dedupeKey, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                let selRC = sqlite3_step(selStmt)
                if selRC == SQLITE_ROW {
                    existed = true
                    oldIn = sqlite3_column_int64(selStmt, 0)
                    oldOut = sqlite3_column_int64(selStmt, 1)
                    oldCR = sqlite3_column_int64(selStmt, 2)
                    oldCC = sqlite3_column_int64(selStmt, 3)
                    oldCost = sqlite3_column_double(selStmt, 4)
                    oldSaved = sqlite3_column_double(selStmt, 5)
                    oldEst = sqlite3_column_int(selStmt, 6)
                    if let c = sqlite3_column_text(selStmt, 7) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldDay = s }
                    }
                    oldHour = Int(sqlite3_column_int(selStmt, 8))
                    if let c = sqlite3_column_text(selStmt, 9) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldProvider = s }
                    }
                    if let c = sqlite3_column_text(selStmt, 10) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldSource = s }
                    }
                    if let c = sqlite3_column_text(selStmt, 11) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldModel = s }
                    }
                    if let c = sqlite3_column_text(selStmt, 12) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldProject = s }
                    }
                    if let c = sqlite3_column_text(selStmt, 13) {
                        let s = String(cString: c)
                        if !s.isEmpty { oldSessionId = s }
                    }
                } else if selRC != SQLITE_DONE {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(selRC), userInfo: [NSLocalizedDescriptionKey: "select dedupe failed: \(msg)"])
                }
                sqlite3_reset(selStmt)

                // 2. Mathematically exact monotonic delta: max(old, new) - old
                let newIn = max(oldIn, r.inputTokens)
                let newOut = max(oldOut, r.outputTokens)
                let newCR = max(oldCR, r.cacheReadTokens)
                let newCC = max(oldCC, r.cacheCreateTokens)
                let newCost = max(oldCost, r.costUSD)
                let newSaved = max(oldSaved, r.cacheSavedUSD)
                let newEst: Int32 = (oldEst != 0 || r.isEstimated) ? 1 : 0

                let dIn = newIn - oldIn
                let dOut = newOut - oldOut
                let dCR = newCR - oldCR
                let dCC = newCC - oldCC
                let dCost = newCost - oldCost
                let dSaved = newSaved - oldSaved
                let dTokens = dIn + dOut + dCR + dCC
                let dTurns: Int64 = existed ? 0 : 1
                let hasPositiveDelta = (dIn > 0 || dOut > 0 || dCR > 0 || dCC > 0 || dCost > 1e-9 || dSaved > 1e-9)

                let shouldMigrateProject = existed && oldProject == "general" && r.project != "general" && !r.project.isEmpty

                // Target bucket: always keep original day/hour/provider/source/model for existing turns
                // to eliminate turns=0 ghost buckets across hour/midnight boundaries, migrating project only from "general".
                let targetDay = existed ? oldDay : r.day
                let targetHour = existed ? oldHour : r.hour
                let targetProvider = existed ? oldProvider : r.provider
                let targetSource = existed ? oldSource : r.source
                let targetModel = existed ? oldModel : r.model
                let targetProject = shouldMigrateProject ? r.project : (existed ? oldProject : r.project)
                let targetSessionId = !r.sessionId.isEmpty ? r.sessionId : oldSessionId

                let isAlreadyCommittedColdReRead = !existed
                    && !prevPrunedThroughDay.isEmpty
                    && !r.day.isEmpty
                    && r.day <= prevPrunedThroughDay

                if !existed || hasPositiveDelta || shouldMigrateProject {
                    sqlite3_reset(dedStmt)
                    sqlite3_bind_text(dedStmt, 1, r.dedupeKey, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int64(dedStmt, 2, newIn)
                    sqlite3_bind_int64(dedStmt, 3, newOut)
                    sqlite3_bind_int64(dedStmt, 4, newCR)
                    sqlite3_bind_int64(dedStmt, 5, newCC)
                    sqlite3_bind_double(dedStmt, 6, newCost)
                    sqlite3_bind_double(dedStmt, 7, newSaved)
                    sqlite3_bind_int(dedStmt, 8, newEst)
                    sqlite3_bind_text(dedStmt, 9, targetDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int(dedStmt, 10, Int32(targetHour))
                    sqlite3_bind_text(dedStmt, 11, targetProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(dedStmt, 12, targetSource, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(dedStmt, 13, targetModel, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(dedStmt, 14, targetProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(dedStmt, 15, targetSessionId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(dedStmt, 16, cursor.path, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    try stepDone(dedStmt, label: "upsert dedupe")

                    if isAlreadyCommittedColdReRead {
                        // Re-hydrated dedupe_state after cold cursor reset (e.g. cp -R inode change) without double-adding to hourly_cube.
                    } else if shouldMigrateProject {
                        // Move full turn totals out of 'general' and into the resolved real project bucket
                        sqlite3_reset(subCubeStmt)
                        sqlite3_bind_int64(subCubeStmt, 1, oldIn)
                        sqlite3_bind_int64(subCubeStmt, 2, oldOut)
                        sqlite3_bind_int64(subCubeStmt, 3, oldCR)
                        sqlite3_bind_int64(subCubeStmt, 4, oldCC)
                        sqlite3_bind_double(subCubeStmt, 5, oldCost)
                        sqlite3_bind_double(subCubeStmt, 6, oldCost)
                        sqlite3_bind_double(subCubeStmt, 7, oldSaved)
                        sqlite3_bind_double(subCubeStmt, 8, oldSaved)
                        sqlite3_bind_int64(subCubeStmt, 9, 1)
                        sqlite3_bind_text(subCubeStmt, 10, oldDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int(subCubeStmt, 11, Int32(oldHour))
                        sqlite3_bind_text(subCubeStmt, 12, oldProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(subCubeStmt, 13, oldSource, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(subCubeStmt, 14, oldModel, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(subCubeStmt, 15, oldProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        try stepDone(subCubeStmt, label: "subtract old general cube")

                        sqlite3_reset(cleanCubeStmt)
                        sqlite3_bind_text(cleanCubeStmt, 1, oldDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int(cleanCubeStmt, 2, Int32(oldHour))
                        sqlite3_bind_text(cleanCubeStmt, 3, oldProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cleanCubeStmt, 4, oldSource, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cleanCubeStmt, 5, oldModel, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cleanCubeStmt, 6, oldProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        try stepDone(cleanCubeStmt, label: "cleanup zero general cube")

                        sqlite3_reset(cubeStmt)
                        sqlite3_bind_text(cubeStmt, 1, targetDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int(cubeStmt, 2, Int32(targetHour))
                        sqlite3_bind_text(cubeStmt, 3, targetProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 4, targetSource, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 5, targetModel, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 6, targetProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int64(cubeStmt, 7, newIn)
                        sqlite3_bind_int64(cubeStmt, 8, newOut)
                        sqlite3_bind_int64(cubeStmt, 9, newCR)
                        sqlite3_bind_int64(cubeStmt, 10, newCC)
                        sqlite3_bind_double(cubeStmt, 11, newCost)
                        sqlite3_bind_double(cubeStmt, 12, newSaved)
                        sqlite3_bind_int(cubeStmt, 13, newEst)
                        sqlite3_bind_int64(cubeStmt, 14, 1)
                        try stepDone(cubeStmt, label: "upsert migrated cube")
                    } else {
                        sqlite3_reset(cubeStmt)
                        sqlite3_bind_text(cubeStmt, 1, targetDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int(cubeStmt, 2, Int32(targetHour))
                        sqlite3_bind_text(cubeStmt, 3, targetProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 4, targetSource, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 5, targetModel, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cubeStmt, 6, targetProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int64(cubeStmt, 7, dIn)
                        sqlite3_bind_int64(cubeStmt, 8, dOut)
                        sqlite3_bind_int64(cubeStmt, 9, dCR)
                        sqlite3_bind_int64(cubeStmt, 10, dCC)
                        sqlite3_bind_double(cubeStmt, 11, dCost)
                        sqlite3_bind_double(cubeStmt, 12, dSaved)
                        sqlite3_bind_int(cubeStmt, 13, newEst)
                        sqlite3_bind_int64(cubeStmt, 14, dTurns)
                        try stepDone(cubeStmt, label: "upsert cube")
                    }

                    if !isAlreadyCommittedColdReRead && (dCost > 1e-9 || dTokens > 0 || dTurns > 0) {
                        batchDelta.costUSD += dCost
                        batchDelta.tokens += dTokens
                        batchDelta.cacheSavedUSD += dSaved
                        batchDelta.turns += dTurns
                        if let providerKind = ProviderKind(rawValue: targetProvider) {
                            batchDelta.byProvider[providerKind, default: 0] += dCost
                        }
                        if !targetProject.isEmpty {
                            batchDelta.byProject[targetProject, default: 0] += dCost
                        }
                        if !targetModel.isEmpty {
                            batchDelta.byModel[targetModel, default: 0] += dCost
                        }
                    }
                }

                if !targetSessionId.isEmpty {
                    sqlite3_reset(sesStmt)
                    sqlite3_bind_text(sesStmt, 1, targetDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(sesStmt, 2, targetSessionId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(sesStmt, 3, targetProvider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(sesStmt, 4, targetProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    try stepDone(sesStmt, label: "upsert session")
                }
            }

            sqlite3_reset(curStmt)
            sqlite3_bind_text(curStmt, 1, cursor.path, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_int64(curStmt, 2, cursor.inode)
            sqlite3_bind_int64(curStmt, 3, cursor.byteOffset)
            sqlite3_bind_int64(curStmt, 4, cursor.lastStepIdx)
            sqlite3_bind_int64(curStmt, 5, cursor.lastGenIdx)
            sqlite3_bind_int64(curStmt, 6, cursor.mtimeNs)
            sqlite3_bind_text(curStmt, 7, cursor.prunedThroughDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            try stepDone(curStmt, label: "upsert cursor")

            try exec("COMMIT;")
            return batchDelta
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func dedupeRowCount() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM dedupe_state;", -1, &stmt, nil) == SQLITE_OK,
              let s = stmt else { return 0 }
        defer { sqlite3_finalize(s) }
        guard sqlite3_step(s) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(s, 0))
    }

    /// Prunes cold historical `dedupe_state` rows belonging to long-untouched files already tracked in `file_cursors`,
    /// preserving `hourly_cube`, unattributed `'general'` sessions, recently active sessions, and Antigravity's latest
    /// generation watermark row while recording `pruned_through_day` on `file_cursors` so inode resets never double-count.
    @discardableResult
    public func compactColdDedupeState(
        now: Date = Date(),
        retentionDays: Int = 45,
        maxRetainedRows: Int = 250_000
    ) throws -> Int {
        guard let db else { return 0 }
        let cal = Self.localGregorianCalendar()
        let todayStart = cal.startOfDay(for: now)
        let effectiveRetention = max(14, retentionDays)
        guard let cutoffDate = cal.date(byAdding: .day, value: -effectiveRetention, to: todayStart),
              let lastPrunedDate = cal.date(byAdding: .day, value: -1, to: cutoffDate) else {
            return 0
        }
        let cutoffDayStr = Self.formatDayKey(cutoffDate, calendar: cal)
        let lastPrunedDayStr = Self.formatDayKey(lastPrunedDate, calendar: cal)
        let cutoffSec = Int64(cutoffDate.timeIntervalSince1970)
        let (cutoffMtimeNs, overflow) = cutoffSec.multipliedReportingOverflow(by: 1_000_000_000)
        let safeCutoffMtimeNs = overflow ? Int64.max : cutoffMtimeNs

        let eligibleWhereClause = """
        day != '' AND day <= ?
          AND project != 'general' AND project != ''
          AND cursor_path != ''
          AND EXISTS (
              SELECT 1 FROM file_cursors fc
              WHERE fc.path = dedupe_state.cursor_path
                AND fc.mtime_ns > 0
                AND fc.mtime_ns < ?
          )
          AND (
              session_id = '' OR NOT EXISTS (
                  SELECT 1 FROM day_sessions ds
                  WHERE ds.session_id = dedupe_state.session_id
                    AND ds.day >= ?
              )
          )
          AND NOT (
              provider = 'antigravity'
              AND rowid = (
                  SELECT MAX(d2.rowid) FROM dedupe_state d2
                  WHERE d2.cursor_path = dedupe_state.cursor_path
              )
          )
        """

        var totalDeleted = 0
        try exec("BEGIN IMMEDIATE;")
        do {
            // 1. Stamp pruned_through_day on file_cursors that own cold rows being pruned
            let markCursorsSQL = """
            UPDATE file_cursors
            SET pruned_through_day = CASE
                WHEN pruned_through_day < ? THEN ?
                ELSE pruned_through_day
            END
            WHERE path IN (
                SELECT DISTINCT cursor_path FROM dedupe_state
                WHERE \(eligibleWhereClause)
            )
            """
            var markStmt: OpaquePointer?
            let markPrep = sqlite3_prepare_v2(db, markCursorsSQL, -1, &markStmt, nil)
            guard markPrep == SQLITE_OK, let ms = markStmt else {
                if let markStmt { sqlite3_finalize(markStmt) }
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "RollupStore", code: Int(markPrep), userInfo: [NSLocalizedDescriptionKey: "markCursors prepare failed: \(msg)"])
            }
            defer { sqlite3_finalize(ms) }
            sqlite3_bind_text(ms, 1, lastPrunedDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(ms, 2, lastPrunedDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(ms, 3, lastPrunedDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_int64(ms, 4, safeCutoffMtimeNs)
            sqlite3_bind_text(ms, 5, cutoffDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            let markStep = sqlite3_step(ms)
            guard markStep == SQLITE_DONE else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "RollupStore", code: Int(markStep), userInfo: [NSLocalizedDescriptionKey: "markCursors step failed: \(msg)"])
            }

            // 2. Delete cold eligible dedupe_state rows
            let deleteSQL = "DELETE FROM dedupe_state WHERE \(eligibleWhereClause)"
            var delStmt: OpaquePointer?
            let delPrep = sqlite3_prepare_v2(db, deleteSQL, -1, &delStmt, nil)
            guard delPrep == SQLITE_OK, let ds = delStmt else {
                if let delStmt { sqlite3_finalize(delStmt) }
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "RollupStore", code: Int(delPrep), userInfo: [NSLocalizedDescriptionKey: "deleteColdDedupe prepare failed: \(msg)"])
            }
            defer { sqlite3_finalize(ds) }
            sqlite3_bind_text(ds, 1, lastPrunedDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_int64(ds, 2, safeCutoffMtimeNs)
            sqlite3_bind_text(ds, 3, cutoffDayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            let delStep = sqlite3_step(ds)
            guard delStep == SQLITE_DONE else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "RollupStore", code: Int(delStep), userInfo: [NSLocalizedDescriptionKey: "deleteColdDedupe step failed: \(msg)"])
            }
            totalDeleted += Int(sqlite3_changes(db))

            // 3. Secondary bounded hard-cap safety net: if table still exceeds maxRetainedRows, prune oldest cold days (> 7d old)
            let capLimit = max(1_000, maxRetainedRows)
            let remaining = dedupeRowCount()
            if remaining > capLimit,
               let recentGuardDate = cal.date(byAdding: .day, value: -7, to: todayStart),
               let lastCapPrunedDate = cal.date(byAdding: .day, value: -1, to: recentGuardDate) {
                let recentGuardStr = Self.formatDayKey(recentGuardDate, calendar: cal)
                let lastCapPrunedStr = Self.formatDayKey(lastCapPrunedDate, calendar: cal)
                let recentGuardSec = Int64(recentGuardDate.timeIntervalSince1970)
                let (rgMtimeNs, rgOverflow) = recentGuardSec.multipliedReportingOverflow(by: 1_000_000_000)
                let safeRecentGuardMtimeNs = rgOverflow ? Int64.max : rgMtimeNs
                let excess = remaining - capLimit

                // Find the day watermark covering `excess` oldest rows matching the full cold-eligibility predicate
                let watermarkSQL = """
                SELECT MAX(day) FROM (
                    SELECT day FROM dedupe_state
                    WHERE \(eligibleWhereClause)
                    ORDER BY day ASC
                    LIMIT ?
                )
                """
                var wmStmt: OpaquePointer?
                let wmPrep = sqlite3_prepare_v2(db, watermarkSQL, -1, &wmStmt, nil)
                guard wmPrep == SQLITE_OK, let ws = wmStmt else {
                    if let wmStmt { sqlite3_finalize(wmStmt) }
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(wmPrep), userInfo: [NSLocalizedDescriptionKey: "watermark prepare failed: \(msg)"])
                }
                var capThroughDay: String?
                do {
                    defer { sqlite3_finalize(ws) }
                    sqlite3_bind_text(ws, 1, lastCapPrunedStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int64(ws, 2, safeRecentGuardMtimeNs)
                    sqlite3_bind_text(ws, 3, recentGuardStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int64(ws, 4, Int64(excess))
                    let wmStep = sqlite3_step(ws)
                    if wmStep == SQLITE_ROW {
                        if let c = sqlite3_column_text(ws, 0) {
                            let s = String(cString: c)
                            if !s.isEmpty { capThroughDay = s }
                        }
                    } else if wmStep != SQLITE_DONE {
                        let msg = String(cString: sqlite3_errmsg(db))
                        throw NSError(domain: "RollupStore", code: Int(wmStep), userInfo: [NSLocalizedDescriptionKey: "watermark step failed: \(msg)"])
                    }
                }

                if let capDay = capThroughDay {
                    let capMarkSQL = """
                    UPDATE file_cursors
                    SET pruned_through_day = CASE WHEN pruned_through_day < ? THEN ? ELSE pruned_through_day END
                    WHERE path IN (SELECT DISTINCT cursor_path FROM dedupe_state WHERE \(eligibleWhereClause))
                    """
                    var cmStmt: OpaquePointer?
                    let cmPrep = sqlite3_prepare_v2(db, capMarkSQL, -1, &cmStmt, nil)
                    guard cmPrep == SQLITE_OK, let cms = cmStmt else {
                        if let cmStmt { sqlite3_finalize(cmStmt) }
                        let msg = String(cString: sqlite3_errmsg(db))
                        throw NSError(domain: "RollupStore", code: Int(cmPrep), userInfo: [NSLocalizedDescriptionKey: "capMark prepare failed: \(msg)"])
                    }
                    do {
                        defer { sqlite3_finalize(cms) }
                        sqlite3_bind_text(cms, 1, capDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cms, 2, capDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_text(cms, 3, capDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int64(cms, 4, safeRecentGuardMtimeNs)
                        sqlite3_bind_text(cms, 5, recentGuardStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        let cmStep = sqlite3_step(cms)
                        guard cmStep == SQLITE_DONE else {
                            let msg = String(cString: sqlite3_errmsg(db))
                            throw NSError(domain: "RollupStore", code: Int(cmStep), userInfo: [NSLocalizedDescriptionKey: "capMark step failed: \(msg)"])
                        }
                    }

                    let capDelSQL = "DELETE FROM dedupe_state WHERE \(eligibleWhereClause)"
                    var cdStmt: OpaquePointer?
                    let cdPrep = sqlite3_prepare_v2(db, capDelSQL, -1, &cdStmt, nil)
                    guard cdPrep == SQLITE_OK, let cds = cdStmt else {
                        if let cdStmt { sqlite3_finalize(cdStmt) }
                        let msg = String(cString: sqlite3_errmsg(db))
                        throw NSError(domain: "RollupStore", code: Int(cdPrep), userInfo: [NSLocalizedDescriptionKey: "capDel prepare failed: \(msg)"])
                    }
                    do {
                        defer { sqlite3_finalize(cds) }
                        sqlite3_bind_text(cds, 1, capDay, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        sqlite3_bind_int64(cds, 2, safeRecentGuardMtimeNs)
                        sqlite3_bind_text(cds, 3, recentGuardStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                        let cdStep = sqlite3_step(cds)
                        guard cdStep == SQLITE_DONE else {
                            let msg = String(cString: sqlite3_errmsg(db))
                            throw NSError(domain: "RollupStore", code: Int(cdStep), userInfo: [NSLocalizedDescriptionKey: "capDel step failed: \(msg)"])
                        }
                        totalDeleted += Int(sqlite3_changes(db))
                    }
                }
            }

            try exec("COMMIT;")
            return totalDeleted
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Re-attributes any sessions currently stored under `"general"` to their newly resolved workspace project
    /// inside a single atomic SQLite transaction, eliminating live-race `"general"` poisoning.
    public func reattributeGeneralSessions(_ resolvedMap: [String: String]) throws -> Int {
        guard let db else { return 0 }
        let cleanMap = resolvedMap.filter { !$0.value.isEmpty && $0.value != "general" }
        guard !cleanMap.isEmpty else { return 0 }

        var generalSessionIDs: [String] = []
        do {
            var findStmt: OpaquePointer?
            let findSQL = """
            SELECT DISTINCT session_id FROM day_sessions WHERE project = 'general'
            UNION
            SELECT DISTINCT session_id FROM dedupe_state WHERE project = 'general' AND session_id != ''
            """
            let prepRC = sqlite3_prepare_v2(db, findSQL, -1, &findStmt, nil)
            guard prepRC == SQLITE_OK, let s = findStmt else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "RollupStore", code: Int(prepRC), userInfo: [NSLocalizedDescriptionKey: "prepare find general sessions failed: \(msg)"])
            }
            defer { sqlite3_finalize(s) }
            while true {
                let stepRC = sqlite3_step(s)
                if stepRC == SQLITE_ROW {
                    if let c = sqlite3_column_text(s, 0) {
                        generalSessionIDs.append(String(cString: c))
                    }
                } else if stepRC == SQLITE_DONE {
                    break
                } else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(stepRC), userInfo: [NSLocalizedDescriptionKey: "find general sessions failed: \(msg)"])
                }
            }
        }
        guard !generalSessionIDs.isEmpty else { return 0 }

        var matches: [(sessionId: String, newProject: String)] = []
        for sessionId in generalSessionIDs {
            let bareId = sessionId.hasPrefix("agy:") ? String(sessionId.dropFirst(4)) : sessionId
            if let resolved = cleanMap[sessionId] ?? cleanMap[bareId] {
                matches.append((sessionId, resolved))
            }
        }
        guard !matches.isEmpty else { return 0 }

        struct BucketMove {
            let day: String
            let hour: Int32
            let provider: String
            let source: String
            let model: String
            let inTok: Int64
            let outTok: Int64
            let crTok: Int64
            let ccTok: Int64
            let costUSD: Double
            let savedUSD: Double
            let isEstimated: Int32
            let turns: Int64
        }

        try exec("BEGIN IMMEDIATE;")
        do {
            let updateDaySessionsSQL = "UPDATE day_sessions SET project = ? WHERE session_id = ? AND project = 'general'"
            let selectDedupeBucketsSQL = """
            SELECT day, hour, provider, source, model,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), SUM(cache_saved), MAX(is_estimated), COUNT(*)
            FROM dedupe_state
            WHERE project = 'general' AND session_id = ?
            GROUP BY day, hour, provider, source, model
            """
            let subtractGeneralCubeSQL = """
            UPDATE hourly_cube
            SET input_tok = MAX(0, input_tok - ?),
                output_tok = MAX(0, output_tok - ?),
                cache_read = MAX(0, cache_read - ?),
                cache_create = MAX(0, cache_create - ?),
                cost_usd = CASE WHEN (cost_usd - ?) < 1e-9 THEN 0.0 ELSE (cost_usd - ?) END,
                cache_saved = CASE WHEN (cache_saved - ?) < 1e-9 THEN 0.0 ELSE (cache_saved - ?) END,
                turns = MAX(0, turns - ?)
            WHERE day = ? AND hour = ? AND provider = ? AND source = ? AND model = ? AND project = 'general'
            """
            let deleteZeroGeneralCubeSQL = """
            DELETE FROM hourly_cube
            WHERE day = ? AND hour = ? AND provider = ? AND source = ? AND model = ? AND project = 'general'
              AND turns <= 0 AND input_tok <= 0 AND output_tok <= 0
              AND cache_read <= 0 AND cache_create <= 0 AND cost_usd <= 1e-7
            """
            let upsertNewCubeSQL = """
            INSERT INTO hourly_cube(day, hour, provider, source, model, project, input_tok, output_tok, cache_read, cache_create, cost_usd, cache_saved, is_estimated, turns)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(day, hour, provider, source, model, project) DO UPDATE SET
                input_tok = input_tok + excluded.input_tok,
                output_tok = output_tok + excluded.output_tok,
                cache_read = cache_read + excluded.cache_read,
                cache_create = cache_create + excluded.cache_create,
                cost_usd = cost_usd + excluded.cost_usd,
                cache_saved = cache_saved + excluded.cache_saved,
                is_estimated = MAX(is_estimated, excluded.is_estimated),
                turns = turns + excluded.turns
            """
            let updateDedupeProjectSQL = "UPDATE dedupe_state SET project = ? WHERE project = 'general' AND session_id = ?"

            var updSesStmt: OpaquePointer?
            var selBucketStmt: OpaquePointer?
            var subCubeStmt: OpaquePointer?
            var delCubeStmt: OpaquePointer?
            var addCubeStmt: OpaquePointer?
            var updDedStmt: OpaquePointer?
            defer {
                sqlite3_finalize(updSesStmt)
                sqlite3_finalize(selBucketStmt)
                sqlite3_finalize(subCubeStmt)
                sqlite3_finalize(delCubeStmt)
                sqlite3_finalize(addCubeStmt)
                sqlite3_finalize(updDedStmt)
            }

            func prepare(_ sql: String, into out: inout OpaquePointer?) throws {
                let rc = sqlite3_prepare_v2(db, sql, -1, &out, nil)
                guard rc == SQLITE_OK else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "prepare failed: \(msg)"])
                }
            }
            func stepDone(_ stmt: OpaquePointer?, label: String) throws {
                let rc = sqlite3_step(stmt)
                guard rc == SQLITE_DONE else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "\(label) failed: \(msg)"])
                }
            }

            try prepare(updateDaySessionsSQL, into: &updSesStmt)
            try prepare(selectDedupeBucketsSQL, into: &selBucketStmt)
            try prepare(subtractGeneralCubeSQL, into: &subCubeStmt)
            try prepare(deleteZeroGeneralCubeSQL, into: &delCubeStmt)
            try prepare(upsertNewCubeSQL, into: &addCubeStmt)
            try prepare(updateDedupeProjectSQL, into: &updDedStmt)

            for match in matches {
                // 1. Re-attribute day_sessions
                sqlite3_reset(updSesStmt)
                sqlite3_bind_text(updSesStmt, 1, match.newProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(updSesStmt, 2, match.sessionId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                try stepDone(updSesStmt, label: "reattribute day_sessions")

                // 2. Gather exact dedupe_state aggregates for this session before mutating
                var moves: [BucketMove] = []
                sqlite3_reset(selBucketStmt)
                sqlite3_bind_text(selBucketStmt, 1, match.sessionId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while true {
                    let stepRC = sqlite3_step(selBucketStmt)
                    if stepRC == SQLITE_ROW {
                        guard let cDay = sqlite3_column_text(selBucketStmt, 0),
                              let cProv = sqlite3_column_text(selBucketStmt, 2),
                              let cSrc = sqlite3_column_text(selBucketStmt, 3),
                              let cMod = sqlite3_column_text(selBucketStmt, 4) else { continue }
                        let dayStr = String(cString: cDay)
                        guard !dayStr.isEmpty else { continue }
                        moves.append(BucketMove(
                            day: dayStr,
                            hour: sqlite3_column_int(selBucketStmt, 1),
                            provider: String(cString: cProv),
                            source: String(cString: cSrc),
                            model: String(cString: cMod),
                            inTok: sqlite3_column_int64(selBucketStmt, 5),
                            outTok: sqlite3_column_int64(selBucketStmt, 6),
                            crTok: sqlite3_column_int64(selBucketStmt, 7),
                            ccTok: sqlite3_column_int64(selBucketStmt, 8),
                            costUSD: sqlite3_column_double(selBucketStmt, 9),
                            savedUSD: sqlite3_column_double(selBucketStmt, 10),
                            isEstimated: sqlite3_column_int(selBucketStmt, 11),
                            turns: sqlite3_column_int64(selBucketStmt, 12)
                        ))
                    } else if stepRC == SQLITE_DONE {
                        break
                    } else {
                        let msg = String(cString: sqlite3_errmsg(db))
                        throw NSError(domain: "RollupStore", code: Int(stepRC), userInfo: [NSLocalizedDescriptionKey: "select dedupe buckets failed: \(msg)"])
                    }
                }
                sqlite3_reset(selBucketStmt)

                // 3. Move exact metrics from 'general' -> newProject in hourly_cube
                for m in moves {
                    sqlite3_reset(subCubeStmt)
                    sqlite3_bind_int64(subCubeStmt, 1, m.inTok)
                    sqlite3_bind_int64(subCubeStmt, 2, m.outTok)
                    sqlite3_bind_int64(subCubeStmt, 3, m.crTok)
                    sqlite3_bind_int64(subCubeStmt, 4, m.ccTok)
                    sqlite3_bind_double(subCubeStmt, 5, m.costUSD)
                    sqlite3_bind_double(subCubeStmt, 6, m.costUSD)
                    sqlite3_bind_double(subCubeStmt, 7, m.savedUSD)
                    sqlite3_bind_double(subCubeStmt, 8, m.savedUSD)
                    sqlite3_bind_int64(subCubeStmt, 9, m.turns)
                    sqlite3_bind_text(subCubeStmt, 10, m.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int(subCubeStmt, 11, m.hour)
                    sqlite3_bind_text(subCubeStmt, 12, m.provider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(subCubeStmt, 13, m.source, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(subCubeStmt, 14, m.model, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    try stepDone(subCubeStmt, label: "subtract general cube")

                    sqlite3_reset(delCubeStmt)
                    sqlite3_bind_text(delCubeStmt, 1, m.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int(delCubeStmt, 2, m.hour)
                    sqlite3_bind_text(delCubeStmt, 3, m.provider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(delCubeStmt, 4, m.source, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(delCubeStmt, 5, m.model, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    try stepDone(delCubeStmt, label: "delete zero general cube")

                    sqlite3_reset(addCubeStmt)
                    sqlite3_bind_text(addCubeStmt, 1, m.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int(addCubeStmt, 2, m.hour)
                    sqlite3_bind_text(addCubeStmt, 3, m.provider, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(addCubeStmt, 4, m.source, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(addCubeStmt, 5, m.model, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_text(addCubeStmt, 6, match.newProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                    sqlite3_bind_int64(addCubeStmt, 7, m.inTok)
                    sqlite3_bind_int64(addCubeStmt, 8, m.outTok)
                    sqlite3_bind_int64(addCubeStmt, 9, m.crTok)
                    sqlite3_bind_int64(addCubeStmt, 10, m.ccTok)
                    sqlite3_bind_double(addCubeStmt, 11, m.costUSD)
                    sqlite3_bind_double(addCubeStmt, 12, m.savedUSD)
                    sqlite3_bind_int(addCubeStmt, 13, m.isEstimated)
                    sqlite3_bind_int64(addCubeStmt, 14, m.turns)
                    try stepDone(addCubeStmt, label: "upsert reattributed cube")
                }

                // 4. Update dedupe_state.project so future streaming deltas stay on the real project
                sqlite3_reset(updDedStmt)
                sqlite3_bind_text(updDedStmt, 1, match.newProject, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(updDedStmt, 2, match.sessionId, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                try stepDone(updDedStmt, label: "reattribute dedupe_state")
            }

            try exec("COMMIT;")
            return matches.count
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func buildSnapshot(
        providerFilter: ProviderFilter = .all,
        rangeDays: Int = 365,
        quotas: [QuotaItem],
        ingestion: IngestionStatus,
        now: Date = Date()
    ) -> UsageSnapshot {
        guard let db else { return .empty }

        return withReadTransaction {
            let cal = Self.localGregorianCalendar()
            let todayStart = cal.startOfDay(for: now)

            let effectiveRangeDays = max(1, rangeDays)
            // Always build full 365-day daily series for heatmap + streaks
            let start365 = cal.date(byAdding: .day, value: -364, to: todayStart) ?? todayStart
            let start365Str = Self.formatDayKey(start365, calendar: cal)
            let rangeStart = cal.date(byAdding: .day, value: -(effectiveRangeDays - 1), to: todayStart) ?? todayStart
            let rangeStartStr = Self.formatDayKey(rangeStart, calendar: cal)
            let todayStr = Self.formatDayKey(todayStart, calendar: cal)

            let prevEnd = cal.date(byAdding: .day, value: -1, to: rangeStart) ?? rangeStart
            let prevStart = cal.date(byAdding: .day, value: -effectiveRangeDays, to: rangeStart) ?? rangeStart
            let prevStartStr = Self.formatDayKey(prevStart, calendar: cal)
            let prevEndStr = Self.formatDayKey(prevEnd, calendar: cal)

            let sparkStart = cal.date(byAdding: .day, value: -13, to: todayStart) ?? todayStart
            let sparkStartStr = Self.formatDayKey(sparkStart, calendar: cal)

            let provClause = providerFilter.providerRawValue.map { " AND provider = '\($0)'" } ?? ""

            // 1. Session counts per day (365d)
            var sessionsByDay: [String: Int] = [:]
            var stmt: OpaquePointer?
            let sesSQL = "SELECT day, COUNT(*) FROM day_sessions WHERE day >= ? AND day <= ?\(provClause) GROUP BY day"
            if sqlite3_prepare_v2(db, sesSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, start365Str, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    if let cDay = sqlite3_column_text(s, 0) {
                        sessionsByDay[String(cString: cDay)] = Int(sqlite3_column_int(s, 1))
                    }
                }
                sqlite3_finalize(s)
            }

            // 2. Top project per day (365d)
            var topProjectByDay: [String: (project: String, cost: Double)] = [:]
            let topProjSQL = "SELECT day, project, SUM(cost_usd) as c FROM hourly_cube WHERE day >= ? AND day <= ?\(provClause) GROUP BY day, +project"
            if sqlite3_prepare_v2(db, topProjSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, start365Str, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cDay = sqlite3_column_text(s, 0), let cProj = sqlite3_column_text(s, 1) else { continue }
                    let d = String(cString: cDay)
                    let p = String(cString: cProj)
                    let cost = sqlite3_column_double(s, 2)
                    if let cur = topProjectByDay[d] {
                        if cost > cur.cost { topProjectByDay[d] = (p, cost) }
                    } else {
                        topProjectByDay[d] = (p, cost)
                    }
                }
                sqlite3_finalize(s)
            }

            // 3. Daily totals for last 365 days
            struct DayAgg {
                var inTok: Int64 = 0, outTok: Int64 = 0, crTok: Int64 = 0, ccTok: Int64 = 0
                var cost = 0.0, saved = 0.0, claudeCost = 0.0, codexCost = 0.0, agyCost = 0.0
                var est = false
            }
            var dayMap: [String: DayAgg] = [:]
            let dailySQL = """
            SELECT day,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), SUM(cache_saved),
                   SUM(CASE WHEN provider='claude' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='codex' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='antigravity' THEN cost_usd ELSE 0 END),
                   MAX(is_estimated)
            FROM hourly_cube
            WHERE day >= ? AND day <= ?\(provClause)
            GROUP BY day
            """
            if sqlite3_prepare_v2(db, dailySQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, start365Str, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cDay = sqlite3_column_text(s, 0) else { continue }
                    let d = String(cString: cDay)
                    dayMap[d] = DayAgg(
                        inTok: sqlite3_column_int64(s, 1),
                        outTok: sqlite3_column_int64(s, 2),
                        crTok: sqlite3_column_int64(s, 3),
                        ccTok: sqlite3_column_int64(s, 4),
                        cost: sqlite3_column_double(s, 5),
                        saved: sqlite3_column_double(s, 6),
                        claudeCost: sqlite3_column_double(s, 7),
                        codexCost: sqlite3_column_double(s, 8),
                        agyCost: sqlite3_column_double(s, 9),
                        est: sqlite3_column_int(s, 10) != 0
                    )
                }
                sqlite3_finalize(s)
            }

            var series: [DayActivity] = []
            series.reserveCapacity(365)
            var weekdayCache: [String: Int] = [:]
            weekdayCache.reserveCapacity(365)
            for offset in 0..<365 {
                guard let date = cal.date(byAdding: .day, value: offset, to: start365) else { continue }
                let dStr = Self.formatDayKey(date, calendar: cal)
                weekdayCache[dStr] = (cal.component(.weekday, from: date) + 5) % 7 // Mon=0...Sun=6
                if let agg = dayMap[dStr] {
                    series.append(DayActivity(
                        day: dStr,
                        date: date,
                        inputTokens: agg.inTok,
                        outputTokens: agg.outTok,
                        cacheReadTokens: agg.crTok,
                        cacheCreateTokens: agg.ccTok,
                        costUSD: agg.cost,
                        cacheSavedUSD: agg.saved,
                        claudeCostUSD: agg.claudeCost,
                        codexCostUSD: agg.codexCost,
                        agyCostUSD: agg.agyCost,
                        sessions: max(sessionsByDay[dStr] ?? 0, agg.cost > 0 ? 1 : 0),
                        topProject: topProjectByDay[dStr]?.project ?? "general",
                        isEstimated: agg.est
                    ))
                } else {
                    series.append(.empty(day: dStr, date: date))
                }
            }

            // Compute current & longest streaks (consecutive active days ending today or yesterday)
            var longest = 0, run = 0
            for item in series {
                if item.costUSD > 0.0001 || item.totalTokens > 0 {
                    run += 1
                    if run > longest { longest = run }
                } else {
                    run = 0
                }
            }
            var current = 0
            var idx = series.count - 1
            if idx >= 0 && series[idx].costUSD <= 0.0001 && series[idx].totalTokens == 0 {
                idx -= 1
            }
            while idx >= 0 && (series[idx].costUSD > 0.0001 || series[idx].totalTokens > 0) {
                current += 1
                idx -= 1
            }

            // 4. Enriched Projects breakdown within rangeDays + 14-day sparklines
            var projSessions: [String: Int] = [:]
            let psSQL = "SELECT project, COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= ? AND day <= ?\(provClause) GROUP BY +project"
            if sqlite3_prepare_v2(db, psSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    if let cp = sqlite3_column_text(s, 0) {
                        projSessions[String(cString: cp)] = Int(sqlite3_column_int(s, 1))
                    }
                }
                sqlite3_finalize(s)
            }

            var sparkDayIndex: [String: Int] = [:]
            sparkDayIndex.reserveCapacity(14)
            for offset in 0..<14 {
                if let d = cal.date(byAdding: .day, value: offset, to: sparkStart) {
                    sparkDayIndex[Self.formatDayKey(d, calendar: cal)] = offset
                }
            }
            var sparklinesByProject: [String: [Double]] = [:]
            let sparkSQL = "SELECT project, day, SUM(cost_usd) FROM hourly_cube WHERE day >= ? AND day <= ?\(provClause) GROUP BY +project, +day"
            if sqlite3_prepare_v2(db, sparkSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, sparkStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cp = sqlite3_column_text(s, 0), let cd = sqlite3_column_text(s, 1) else { continue }
                    let dKey = String(cString: cd)
                    guard let slot = sparkDayIndex[dKey] else { continue }
                    let projName = String(cString: cp)
                    var arr = sparklinesByProject[projName] ?? Array(repeating: 0.0, count: 14)
                    arr[slot] = sqlite3_column_double(s, 2)
                    sparklinesByProject[projName] = arr
                }
                sqlite3_finalize(s)
            }

            var projects: [ProjectStat] = []
            let projSQL = """
            SELECT project,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), SUM(cache_saved),
                   SUM(CASE WHEN provider='claude' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='codex' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='antigravity' THEN cost_usd ELSE 0 END),
                   SUM(turns),
                   MAX(day)
            FROM hourly_cube
            WHERE day >= ? AND day <= ?\(provClause)
            GROUP BY +project
            ORDER BY SUM(cost_usd) DESC
            LIMIT 60
            """
            if sqlite3_prepare_v2(db, projSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cp = sqlite3_column_text(s, 0) else { continue }
                    let name = String(cString: cp)
                    let inTok = sqlite3_column_int64(s, 1)
                    let outTok = sqlite3_column_int64(s, 2)
                    let crTok = sqlite3_column_int64(s, 3)
                    let ccTok = sqlite3_column_int64(s, 4)
                    let turns = sqlite3_column_int64(s, 10)
                    let lastActiveDay = sqlite3_column_text(s, 11).map { String(cString: $0) }
                    let cacheDenom = inTok + crTok + ccTok
                    let cacheHitRate = cacheDenom > 0 ? Double(crTok) / Double(cacheDenom) : 0.0
                    let rawSessions = projSessions[name] ?? 0
                    let resolvedSessions = rawSessions > 0 ? rawSessions : (turns > 0 ? 1 : 0)

                    projects.append(ProjectStat(
                        project: name,
                        totalTokens: inTok + outTok + crTok + ccTok,
                        costUSD: sqlite3_column_double(s, 5),
                        cacheSavedUSD: sqlite3_column_double(s, 6),
                        claudeCostUSD: sqlite3_column_double(s, 7),
                        codexCostUSD: sqlite3_column_double(s, 8),
                        agyCostUSD: sqlite3_column_double(s, 9),
                        sessions: resolvedSessions,
                        turns: turns,
                        cacheHitRate: cacheHitRate,
                        lastActiveDay: lastActiveDay,
                        dailyCosts: sparklinesByProject[name] ?? Array(repeating: 0.0, count: 14)
                    ))
                }
                sqlite3_finalize(s)
            }

            // 5. Enriched Models breakdown within rangeDays
            var models: [ModelStat] = []
            let modelSQL = """
            SELECT model, provider,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), MAX(is_estimated),
                   SUM(turns), SUM(cache_saved)
            FROM hourly_cube
            WHERE day >= ? AND day <= ?\(provClause)
            GROUP BY model, provider
            ORDER BY SUM(cost_usd) DESC
            LIMIT 40
            """
            if sqlite3_prepare_v2(db, modelSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cm = sqlite3_column_text(s, 0), let cp = sqlite3_column_text(s, 1) else { continue }
                    let inTok = sqlite3_column_int64(s, 2)
                    let outTok = sqlite3_column_int64(s, 3)
                    let crTok = sqlite3_column_int64(s, 4)
                    let ccTok = sqlite3_column_int64(s, 5)
                    let cacheDenom = inTok + crTok + ccTok
                    let cacheHitRate = cacheDenom > 0 ? Double(crTok) / Double(cacheDenom) : 0.0

                    models.append(ModelStat(
                        model: String(cString: cm),
                        provider: String(cString: cp),
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: crTok,
                        cacheCreateTokens: ccTok,
                        costUSD: sqlite3_column_double(s, 6),
                        isEstimated: sqlite3_column_int(s, 7) != 0,
                        turns: sqlite3_column_int64(s, 8),
                        cacheSavedUSD: sqlite3_column_double(s, 9),
                        cacheHitRate: cacheHitRate
                    ))
                }
                sqlite3_finalize(s)
            }

            // 6. Precomputed Deep Analytics (AnalyticsSummary)
            let todayActivity = series.last(where: { $0.day == todayStr }) ?? .empty(day: todayStr, date: todayStart)
            let analytics = buildAnalyticsSummary(
                db: db,
                now: now,
                calendar: cal,
                series: series,
                todayActivity: todayActivity,
                weekdayCache: weekdayCache,
                effectiveRangeDays: effectiveRangeDays,
                rangeStartStr: rangeStartStr,
                todayStr: todayStr,
                prevStartStr: prevStartStr,
                prevEndStr: prevEndStr,
                provClause: provClause
            )

            return UsageSnapshot(
                generatedAt: now,
                dailySeries: series,
                today: todayActivity,
                currentStreakDays: current,
                longestStreakDays: longest,
                projects: projects,
                models: models,
                quotas: quotas,
                ingestion: ingestion,
                analytics: analytics
            )
        }
    }

    private func buildAnalyticsSummary(
        db: OpaquePointer,
        now: Date,
        calendar cal: Calendar,
        series: [DayActivity],
        todayActivity: DayActivity,
        weekdayCache initialWeekdayCache: [String: Int],
        effectiveRangeDays: Int,
        rangeStartStr: String,
        todayStr: String,
        prevStartStr: String,
        prevEndStr: String,
        provClause: String
    ) -> AnalyticsSummary {
        var stmt: OpaquePointer?
        var weekdayCache = initialWeekdayCache

        // 6a. Hourly Rhythm + 7x24 Activity Matrices + Weekday Breakdown in a single pass
        var hourCost = Array(repeating: 0.0, count: 24)
        var hourTokens = Array(repeating: Int64(0), count: 24)
        var hourTurns = Array(repeating: Int64(0), count: 24)

        var costMatrix = Array(repeating: Array(repeating: 0.0, count: 24), count: 7)
        var turnsMatrix = Array(repeating: Array(repeating: Int64(0), count: 24), count: 7)
        var wdCost = Array(repeating: 0.0, count: 7)
        var wdTokens = Array(repeating: Int64(0), count: 7)
        var wdTurns = Array(repeating: Int64(0), count: 7)
        var wdActiveDays = Array(repeating: Set<String>(), count: 7)

        let rhythmSQL = """
        SELECT day, hour,
               SUM(cost_usd),
               SUM(input_tok + output_tok + cache_read + cache_create),
               SUM(turns)
        FROM hourly_cube
        WHERE day >= ? AND day <= ?\(provClause)
        GROUP BY day, hour
        """
        if sqlite3_prepare_v2(db, rhythmSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            while sqlite3_step(s) == SQLITE_ROW {
                guard let cDay = sqlite3_column_text(s, 0) else { continue }
                let dayKey = String(cString: cDay)
                let h = Int(sqlite3_column_int(s, 1))
                guard h >= 0 && h < 24 else { continue }
                let cost = sqlite3_column_double(s, 2)
                let tokens = sqlite3_column_int64(s, 3)
                let turns = sqlite3_column_int64(s, 4)

                hourCost[h] += cost
                hourTokens[h] += tokens
                hourTurns[h] += turns

                let wd: Int?
                if let cached = weekdayCache[dayKey] {
                    wd = cached
                } else {
                    let computed = Self.weekdayMon0(fromDayKey: dayKey, calendar: cal)
                    if let computed { weekdayCache[dayKey] = computed }
                    wd = computed
                }
                if let wd, wd >= 0 && wd < 7 {
                    costMatrix[wd][h] += cost
                    turnsMatrix[wd][h] += turns
                    wdCost[wd] += cost
                    wdTokens[wd] += tokens
                    wdTurns[wd] += turns
                    if cost > 0.0001 || tokens > 0 {
                        wdActiveDays[wd].insert(dayKey)
                    }
                }
            }
            sqlite3_finalize(s)
        }

        let hourlyRhythm: [HourlyBucket] = (0..<24).map { h in
            HourlyBucket(hour: h, costUSD: hourCost[h], tokens: hourTokens[h], turns: hourTurns[h])
        }
        let peakHour: Int? = {
            guard let best = hourlyRhythm.max(by: { $0.costUSD < $1.costUSD }), best.costUSD > 0 else {
                return nil
            }
            return best.hour
        }()

        let weekdayBreakdown: [WeekdayBucket] = (0..<7).map { wd in
            let activeCount = wdActiveDays[wd].count
            return WeekdayBucket(
                weekday: wd,
                shortLabel: WeekdayBucket.shortLabels[wd],
                costUSD: wdCost[wd],
                tokens: wdTokens[wd],
                turns: wdTurns[wd],
                activeDays: activeCount,
                avgDailyCostUSD: activeCount > 0 ? wdCost[wd] / Double(activeCount) : 0.0
            )
        }
        let peakWeekday: Int? = {
            guard let best = weekdayBreakdown.max(by: { $0.costUSD < $1.costUSD }), best.costUSD > 0 else {
                return nil
            }
            return best.weekday
        }()

        // 6b. Current Range Totals (for Efficiency + PeriodDelta + BurnRate)
        var curIn: Int64 = 0, curOut: Int64 = 0, curCR: Int64 = 0, curCC: Int64 = 0
        var curCost = 0.0, curSaved = 0.0, curEstCost = 0.0
        var curTurns: Int64 = 0
        let curTotalsSQL = """
        SELECT COALESCE(SUM(input_tok), 0),
               COALESCE(SUM(output_tok), 0),
               COALESCE(SUM(cache_read), 0),
               COALESCE(SUM(cache_create), 0),
               COALESCE(SUM(cost_usd), 0),
               COALESCE(SUM(cache_saved), 0),
               COALESCE(SUM(turns), 0),
               COALESCE(SUM(CASE WHEN is_estimated != 0 THEN cost_usd ELSE 0 END), 0)
        FROM hourly_cube
        WHERE day >= ? AND day <= ?\(provClause)
        """
        if sqlite3_prepare_v2(db, curTotalsSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if sqlite3_step(s) == SQLITE_ROW {
                curIn = sqlite3_column_int64(s, 0)
                curOut = sqlite3_column_int64(s, 1)
                curCR = sqlite3_column_int64(s, 2)
                curCC = sqlite3_column_int64(s, 3)
                curCost = sqlite3_column_double(s, 4)
                curSaved = sqlite3_column_double(s, 5)
                curTurns = sqlite3_column_int64(s, 6)
                curEstCost = sqlite3_column_double(s, 7)
            }
            sqlite3_finalize(s)
        }
        let curTotalTokens = curIn + curOut + curCR + curCC

        var curSessions = 0
        let curSesSQL = "SELECT COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= ? AND day <= ?\(provClause)"
        if sqlite3_prepare_v2(db, curSesSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if sqlite3_step(s) == SQLITE_ROW {
                curSessions = Int(sqlite3_column_int(s, 0))
            }
            sqlite3_finalize(s)
        }

        // 6c. Previous Equal-Length Period Delta
        var prevCost = 0.0
        var prevTokens: Int64 = 0
        var prevTurns: Int64 = 0
        let prevTotalsSQL = """
        SELECT COALESCE(SUM(cost_usd), 0),
               COALESCE(SUM(input_tok + output_tok + cache_read + cache_create), 0),
               COALESCE(SUM(turns), 0)
        FROM hourly_cube
        WHERE day >= ? AND day <= ?\(provClause)
        """
        if sqlite3_prepare_v2(db, prevTotalsSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, prevStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, prevEndStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if sqlite3_step(s) == SQLITE_ROW {
                prevCost = sqlite3_column_double(s, 0)
                prevTokens = sqlite3_column_int64(s, 1)
                prevTurns = sqlite3_column_int64(s, 2)
            }
            sqlite3_finalize(s)
        }

        var prevSessions = 0
        let prevSesSQL = "SELECT COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= ? AND day <= ?\(provClause)"
        if sqlite3_prepare_v2(db, prevSesSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, prevStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, prevEndStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            if sqlite3_step(s) == SQLITE_ROW {
                prevSessions = Int(sqlite3_column_int(s, 0))
            }
            sqlite3_finalize(s)
        }

        let periodDelta = PeriodDelta(
            costChangeRatio: prevCost > 0 ? (curCost - prevCost) / prevCost : nil,
            tokensChangeRatio: prevTokens > 0 ? Double(curTotalTokens - prevTokens) / Double(prevTokens) : nil,
            turnsChangeRatio: prevTurns > 0 ? Double(curTurns - prevTurns) / Double(prevTurns) : nil,
            sessionsChangeRatio: prevSessions > 0 ? Double(curSessions - prevSessions) / Double(prevSessions) : nil,
            previousCostUSD: prevCost,
            previousTokens: prevTokens,
            previousTurns: prevTurns,
            previousSessions: prevSessions
        )

        // 6d. Burn Rate Summary
        let elapsedHours = max(0.25, Double(cal.component(.hour, from: now)) + Double(cal.component(.minute, from: now)) / 60.0)
        let todayHourlyRate = todayActivity.costUSD / elapsedHours
        let projectedToday = todayActivity.costUSD > 0 ? (todayHourlyRate * 24.0) : 0.0

        let rangeSeries = Array(series.suffix(min(series.count, effectiveRangeDays)))
        var activeDaysInRange = 0
        var firstActiveIndex: Int?
        var peakDayKey: String?
        var peakDayCost = 0.0

        for (index, item) in rangeSeries.enumerated() {
            if item.costUSD > 0.0001 || item.totalTokens > 0 {
                activeDaysInRange += 1
                if firstActiveIndex == nil { firstActiveIndex = index }
            }
            if item.costUSD > peakDayCost {
                peakDayCost = item.costUSD
                peakDayKey = item.day
            }
        }
        let daysSinceFirstActivity = firstActiveIndex.map { rangeSeries.count - $0 } ?? effectiveRangeDays
        let calendarDivisor = min(effectiveRangeDays, max(1, daysSinceFirstActivity))
        let avgActiveDayCost = activeDaysInRange > 0 ? (curCost / Double(activeDaysInRange)) : 0.0
        let avgCalendarDayCost = curCost > 0 ? (curCost / Double(calendarDivisor)) : 0.0
        let projectedMonthly = avgCalendarDayCost * 30.0

        let burnRate = BurnRateSummary(
            todayElapsedHours: elapsedHours,
            todayHourlyRateUSD: todayHourlyRate,
            projectedTodayUSD: projectedToday,
            avgActiveDayCostUSD: avgActiveDayCost,
            avgCalendarDayCostUSD: avgCalendarDayCost,
            projectedMonthlyUSD: projectedMonthly,
            peakDayKey: peakDayCost > 0 ? peakDayKey : nil,
            peakDayCostUSD: peakDayCost
        )

        // 6e. Efficiency Summary
        let effectiveSessions = curSessions > 0 ? curSessions : (curTurns > 0 ? 1 : 0)
        let cacheDenom = curIn + curCR + curCC
        let grossEquivalent = curCost + curSaved
        let efficiency = EfficiencySummary(
            totalTurns: curTurns,
            costPerTurn: curTurns > 0 ? (curCost / Double(curTurns)) : 0.0,
            tokensPerTurn: curTurns > 0 ? (Double(curTotalTokens) / Double(curTurns)) : 0.0,
            turnsPerSession: effectiveSessions > 0 ? (Double(curTurns) / Double(effectiveSessions)) : 0.0,
            costPerSession: effectiveSessions > 0 ? (curCost / Double(effectiveSessions)) : 0.0,
            costPerMillionTokens: curTotalTokens > 0 ? (curCost * 1_000_000.0 / Double(curTotalTokens)) : 0.0,
            cacheHitRate: cacheDenom > 0 ? (Double(curCR) / Double(cacheDenom)) : 0.0,
            effectiveCacheDiscount: grossEquivalent > 0 ? (curSaved / grossEquivalent) : 0.0,
            grossAPIEquivalentUSD: grossEquivalent,
            outputToInputRatio: cacheDenom > 0 ? (Double(curOut) / Double(cacheDenom)) : 0.0,
            estimatedCostShare: curCost > 0.000001 ? (curEstCost / curCost) : 0.0,
            cacheReadTokens: curCR,
            cacheCreateTokens: curCC
        )

        // 6f. Provider Summaries (ALWAYS unfiltered across ALL providers; lastActiveDay across full DB via O(log N) seeks)
        var lastActiveByProvider: [String: String] = [:]
        let lastActiveSQL = """
        SELECT day
        FROM hourly_cube
        WHERE provider = ? AND day <= ?
          AND (cost_usd > 0 OR (input_tok + output_tok + cache_read + cache_create) > 0)
        ORDER BY day DESC
        LIMIT 1
        """
        if sqlite3_prepare_v2(db, lastActiveSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            defer { sqlite3_finalize(s) }
            for kind in ProviderKind.allCases {
                sqlite3_reset(s)
                sqlite3_bind_text(s, 1, kind.rawValue, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if sqlite3_step(s) == SQLITE_ROW, let cd = sqlite3_column_text(s, 0) {
                    lastActiveByProvider[kind.rawValue] = String(cString: cd)
                }
            }
        }

        var sessionsByProvider: [String: Int] = [:]
        let provSesSQL = "SELECT provider, COUNT(DISTINCT session_id) FROM day_sessions WHERE day >= ? AND day <= ? GROUP BY +provider"
        if sqlite3_prepare_v2(db, provSesSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            while sqlite3_step(s) == SQLITE_ROW {
                if let cp = sqlite3_column_text(s, 0) {
                    sessionsByProvider[String(cString: cp)] = Int(sqlite3_column_int(s, 1))
                }
            }
            sqlite3_finalize(s)
        }

        struct ProvRangeAgg {
            var inTok: Int64 = 0, outTok: Int64 = 0, crTok: Int64 = 0, ccTok: Int64 = 0
            var cost = 0.0, saved = 0.0
            var turns: Int64 = 0
        }
        var rangeByProvider: [String: ProvRangeAgg] = [:]
        var allProvidersRangeCost = 0.0
        let provRangeSQL = """
        SELECT provider,
               SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
               SUM(cost_usd), SUM(cache_saved), SUM(turns)
        FROM hourly_cube
        WHERE day >= ? AND day <= ?
        GROUP BY +provider
        """
        if sqlite3_prepare_v2(db, provRangeSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
            sqlite3_bind_text(s, 1, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            sqlite3_bind_text(s, 2, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            while sqlite3_step(s) == SQLITE_ROW {
                guard let cp = sqlite3_column_text(s, 0) else { continue }
                let key = String(cString: cp)
                let cost = sqlite3_column_double(s, 5)
                allProvidersRangeCost += cost
                rangeByProvider[key] = ProvRangeAgg(
                    inTok: sqlite3_column_int64(s, 1),
                    outTok: sqlite3_column_int64(s, 2),
                    crTok: sqlite3_column_int64(s, 3),
                    ccTok: sqlite3_column_int64(s, 4),
                    cost: cost,
                    saved: sqlite3_column_double(s, 6),
                    turns: sqlite3_column_int64(s, 7)
                )
            }
            sqlite3_finalize(s)
        }

        var providerSummaries: [ProviderSummary] = []
        for kind in ProviderKind.allCases {
            let agg = rangeByProvider[kind.rawValue]
            let lastActive = lastActiveByProvider[kind.rawValue]
            guard agg != nil || lastActive != nil else { continue }
            let inTok = agg?.inTok ?? 0
            let outTok = agg?.outTok ?? 0
            let crTok = agg?.crTok ?? 0
            let ccTok = agg?.ccTok ?? 0
            let totalTok = inTok + outTok + crTok + ccTok
            let cost = agg?.cost ?? 0.0
            let saved = agg?.saved ?? 0.0
            let turns = agg?.turns ?? 0
            let rawSes = sessionsByProvider[kind.rawValue] ?? 0
            let ses = rawSes > 0 ? rawSes : (turns > 0 ? 1 : 0)
            let cDenom = inTok + crTok + ccTok

            providerSummaries.append(ProviderSummary(
                provider: kind,
                costUSD: cost,
                costShare: allProvidersRangeCost > 0 ? (cost / allProvidersRangeCost) : 0.0,
                tokens: totalTok,
                turns: turns,
                sessions: ses,
                cacheSavedUSD: saved,
                cacheHitRate: cDenom > 0 ? (Double(crTok) / Double(cDenom)) : 0.0,
                avgCostPerTurn: turns > 0 ? (cost / Double(turns)) : 0.0,
                lastActiveDay: lastActive
            ))
        }
        providerSummaries.sort { a, b in
            if abs(a.costUSD - b.costUSD) > 1e-9 { return a.costUSD > b.costUSD }
            let aDay = a.lastActiveDay ?? ""
            let bDay = b.lastActiveDay ?? ""
            if aDay != bDay { return aDay > bDay }
            return a.provider.rawValue < b.provider.rawValue
        }

        let dominantProvider: ProviderKind? = {
            if let top = providerSummaries.first, top.costUSD > 0 || top.tokens > 0 || top.lastActiveDay != nil {
                return top.provider
            }
            return nil
        }()

        return AnalyticsSummary(
            hourlyRhythm: hourlyRhythm,
            weekdayBreakdown: weekdayBreakdown,
            activityCostMatrix: costMatrix,
            activityTurnsMatrix: turnsMatrix,
            peakHour: peakHour,
            peakWeekday: peakWeekday,
            periodDelta: periodDelta,
            burnRate: burnRate,
            efficiency: efficiency,
            providerSummaries: providerSummaries,
            dominantProvider: dominantProvider
        )
    }

    public func fetchProjectDetail(
        project: String,
        rangeDays: Int,
        provider: ProviderFilter,
        now: Date = Date()
    ) -> ProjectDetailBreakdown {
        guard let db else {
            return ProjectDetailBreakdown(
                project: project,
                totalCostUSD: 0,
                totalTokens: 0,
                cacheSavedUSD: 0,
                turns: 0,
                sessions: 0,
                cacheHitRate: 0,
                lastActiveDay: nil,
                claudeCostUSD: 0,
                codexCostUSD: 0,
                agyCostUSD: 0,
                dailySeries: [],
                topModels: [],
                hourlyCosts: Array(repeating: 0.0, count: 24)
            )
        }

        return withReadTransaction {
            let cal = Self.localGregorianCalendar()
            let todayStart = cal.startOfDay(for: now)

            let effectiveRangeDays = max(1, rangeDays)
            let rangeStart = cal.date(byAdding: .day, value: -(effectiveRangeDays - 1), to: todayStart) ?? todayStart
            let rangeStartStr = Self.formatDayKey(rangeStart, calendar: cal)
            let todayStr = Self.formatDayKey(todayStart, calendar: cal)
            let provClause = provider.providerRawValue.map { " AND provider = '\($0)'" } ?? ""

            var stmt: OpaquePointer?

            // 1. Aggregate project totals + provider split + lastActiveDay
            var inTok: Int64 = 0, outTok: Int64 = 0, crTok: Int64 = 0, ccTok: Int64 = 0
            var totalCost = 0.0, cacheSaved = 0.0
            var turns: Int64 = 0
            var claudeCost = 0.0, codexCost = 0.0, agyCost = 0.0
            var lastActiveDay: String?

            let totSQL = """
            SELECT COALESCE(SUM(input_tok), 0), COALESCE(SUM(output_tok), 0),
                   COALESCE(SUM(cache_read), 0), COALESCE(SUM(cache_create), 0),
                   COALESCE(SUM(cost_usd), 0), COALESCE(SUM(cache_saved), 0),
                   COALESCE(SUM(turns), 0),
                   COALESCE(SUM(CASE WHEN provider='claude' THEN cost_usd ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN provider='codex' THEN cost_usd ELSE 0 END), 0),
                   COALESCE(SUM(CASE WHEN provider='antigravity' THEN cost_usd ELSE 0 END), 0),
                   MAX(day)
            FROM hourly_cube
            WHERE project = ? AND day >= ? AND day <= ?\(provClause)
            """
            if sqlite3_prepare_v2(db, totSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, project, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 3, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if sqlite3_step(s) == SQLITE_ROW {
                    inTok = sqlite3_column_int64(s, 0)
                    outTok = sqlite3_column_int64(s, 1)
                    crTok = sqlite3_column_int64(s, 2)
                    ccTok = sqlite3_column_int64(s, 3)
                    totalCost = sqlite3_column_double(s, 4)
                    cacheSaved = sqlite3_column_double(s, 5)
                    turns = sqlite3_column_int64(s, 6)
                    claudeCost = sqlite3_column_double(s, 7)
                    codexCost = sqlite3_column_double(s, 8)
                    agyCost = sqlite3_column_double(s, 9)
                    lastActiveDay = sqlite3_column_text(s, 10).map { String(cString: $0) }
                }
                sqlite3_finalize(s)
            }

            let totalTokens = inTok + outTok + crTok + ccTok
            let cacheDenom = inTok + crTok + ccTok
            let cacheHitRate = cacheDenom > 0 ? (Double(crTok) / Double(cacheDenom)) : 0.0

            // 2. Distinct sessions
            var rawSessions = 0
            let sesSQL = "SELECT COUNT(DISTINCT session_id) FROM day_sessions WHERE project = ? AND day >= ? AND day <= ?\(provClause)"
            if sqlite3_prepare_v2(db, sesSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, project, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 3, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                if sqlite3_step(s) == SQLITE_ROW {
                    rawSessions = Int(sqlite3_column_int(s, 0))
                }
                sqlite3_finalize(s)
            }
            let sessions = rawSessions > 0 ? rawSessions : (turns > 0 ? 1 : 0)

            // 3. Daily series (dense calendar series ending today across min(rangeDays, 365) days)
            var dayPointsByKey: [String: ProjectDayPoint] = [:]
            let daySQL = """
            SELECT day, SUM(cost_usd), SUM(input_tok + output_tok + cache_read + cache_create), SUM(turns)
            FROM hourly_cube
            WHERE project = ? AND day >= ? AND day <= ?\(provClause)
            GROUP BY day
            ORDER BY day ASC
            """
            if sqlite3_prepare_v2(db, daySQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, project, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 3, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cd = sqlite3_column_text(s, 0) else { continue }
                    let dKey = String(cString: cd)
                    dayPointsByKey[dKey] = ProjectDayPoint(
                        dayKey: dKey,
                        costUSD: sqlite3_column_double(s, 1),
                        tokens: sqlite3_column_int64(s, 2),
                        turns: sqlite3_column_int64(s, 3)
                    )
                }
                sqlite3_finalize(s)
            }

            let denseDays = min(effectiveRangeDays, 365)
            let denseStart = cal.date(byAdding: .day, value: -(denseDays - 1), to: todayStart) ?? todayStart
            var dailySeries: [ProjectDayPoint] = []
            dailySeries.reserveCapacity(denseDays)
            for offset in 0..<denseDays {
                guard let date = cal.date(byAdding: .day, value: offset, to: denseStart) else { continue }
                let dKey = Self.formatDayKey(date, calendar: cal)
                dailySeries.append(dayPointsByKey[dKey] ?? ProjectDayPoint(dayKey: dKey, costUSD: 0, tokens: 0, turns: 0))
            }

            // 4. Top 10 models in range for this project
            var topModels: [ModelStat] = []
            let modSQL = """
            SELECT model, provider,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), MAX(is_estimated),
                   SUM(turns), SUM(cache_saved)
            FROM hourly_cube
            WHERE project = ? AND day >= ? AND day <= ?\(provClause)
            GROUP BY model, provider
            ORDER BY SUM(cost_usd) DESC
            LIMIT 10
            """
            if sqlite3_prepare_v2(db, modSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, project, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 3, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cm = sqlite3_column_text(s, 0), let cp = sqlite3_column_text(s, 1) else { continue }
                    let mIn = sqlite3_column_int64(s, 2)
                    let mOut = sqlite3_column_int64(s, 3)
                    let mCR = sqlite3_column_int64(s, 4)
                    let mCC = sqlite3_column_int64(s, 5)
                    let mDenom = mIn + mCR + mCC
                    topModels.append(ModelStat(
                        model: String(cString: cm),
                        provider: String(cString: cp),
                        inputTokens: mIn,
                        outputTokens: mOut,
                        cacheReadTokens: mCR,
                        cacheCreateTokens: mCC,
                        costUSD: sqlite3_column_double(s, 6),
                        isEstimated: sqlite3_column_int(s, 7) != 0,
                        turns: sqlite3_column_int64(s, 8),
                        cacheSavedUSD: sqlite3_column_double(s, 9),
                        cacheHitRate: mDenom > 0 ? (Double(mCR) / Double(mDenom)) : 0.0
                    ))
                }
                sqlite3_finalize(s)
            }

            // 5. 24-element hourly cost array
            var hourlyCosts = Array(repeating: 0.0, count: 24)
            let hrSQL = """
            SELECT hour, SUM(cost_usd)
            FROM hourly_cube
            WHERE project = ? AND day >= ? AND day <= ?\(provClause)
            GROUP BY hour
            """
            if sqlite3_prepare_v2(db, hrSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, project, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 2, rangeStartStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(s, 3, todayStr, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    let h = Int(sqlite3_column_int(s, 0))
                    if h >= 0 && h < 24 {
                        hourlyCosts[h] = sqlite3_column_double(s, 1)
                    }
                }
                sqlite3_finalize(s)
            }

            return ProjectDetailBreakdown(
                project: project,
                totalCostUSD: totalCost,
                totalTokens: totalTokens,
                cacheSavedUSD: cacheSaved,
                turns: turns,
                sessions: sessions,
                cacheHitRate: cacheHitRate,
                lastActiveDay: lastActiveDay,
                claudeCostUSD: claudeCost,
                codexCostUSD: codexCost,
                agyCostUSD: agyCost,
                dailySeries: dailySeries,
                topModels: topModels,
                hourlyCosts: hourlyCosts
            )
        }
    }

    public func dayBreakdown(for day: DayActivity, providerFilter: ProviderFilter = .all) -> DayDetailBreakdown {
        guard let db else { return DayDetailBreakdown(day: day, projects: [], models: []) }

        return withReadTransaction {
            let provClause = providerFilter.providerRawValue.map { " AND provider = '\($0)'" } ?? ""

            var projSessions: [String: Int] = [:]
            var stmt: OpaquePointer?
            let psSQL = "SELECT project, COUNT(DISTINCT session_id) FROM day_sessions WHERE day = ?\(provClause) GROUP BY project"
            if sqlite3_prepare_v2(db, psSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, day.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    if let cp = sqlite3_column_text(s, 0) {
                        projSessions[String(cString: cp)] = Int(sqlite3_column_int(s, 1))
                    }
                }
                sqlite3_finalize(s)
            }

            var projects: [ProjectStat] = []
            let pSQL = """
            SELECT project,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), SUM(cache_saved),
                   SUM(CASE WHEN provider='claude' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='codex' THEN cost_usd ELSE 0 END),
                   SUM(CASE WHEN provider='antigravity' THEN cost_usd ELSE 0 END),
                   SUM(turns)
            FROM hourly_cube
            WHERE day = ?\(provClause)
            GROUP BY project
            ORDER BY SUM(cost_usd) DESC
            """
            if sqlite3_prepare_v2(db, pSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, day.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cp = sqlite3_column_text(s, 0) else { continue }
                    let projName = String(cString: cp)
                    let inTok = sqlite3_column_int64(s, 1)
                    let outTok = sqlite3_column_int64(s, 2)
                    let crTok = sqlite3_column_int64(s, 3)
                    let ccTok = sqlite3_column_int64(s, 4)
                    let turns = sqlite3_column_int64(s, 10)
                    let cDenom = inTok + crTok + ccTok
                    let rawSessions = projSessions[projName] ?? 0
                    projects.append(ProjectStat(
                        project: projName,
                        totalTokens: inTok + outTok + crTok + ccTok,
                        costUSD: sqlite3_column_double(s, 5),
                        cacheSavedUSD: sqlite3_column_double(s, 6),
                        claudeCostUSD: sqlite3_column_double(s, 7),
                        codexCostUSD: sqlite3_column_double(s, 8),
                        agyCostUSD: sqlite3_column_double(s, 9),
                        sessions: rawSessions > 0 ? rawSessions : (turns > 0 ? 1 : 0),
                        turns: turns,
                        cacheHitRate: cDenom > 0 ? (Double(crTok) / Double(cDenom)) : 0.0,
                        lastActiveDay: day.day
                    ))
                }
                sqlite3_finalize(s)
            }

            var models: [ModelStat] = []
            let mSQL = """
            SELECT model, provider,
                   SUM(input_tok), SUM(output_tok), SUM(cache_read), SUM(cache_create),
                   SUM(cost_usd), MAX(is_estimated),
                   SUM(turns), SUM(cache_saved)
            FROM hourly_cube
            WHERE day = ?\(provClause)
            GROUP BY model, provider
            ORDER BY SUM(cost_usd) DESC
            """
            if sqlite3_prepare_v2(db, mSQL, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                sqlite3_bind_text(s, 1, day.day, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cm = sqlite3_column_text(s, 0), let cp = sqlite3_column_text(s, 1) else { continue }
                    let inTok = sqlite3_column_int64(s, 2)
                    let outTok = sqlite3_column_int64(s, 3)
                    let crTok = sqlite3_column_int64(s, 4)
                    let ccTok = sqlite3_column_int64(s, 5)
                    let cDenom = inTok + crTok + ccTok
                    models.append(ModelStat(
                        model: String(cString: cm),
                        provider: String(cString: cp),
                        inputTokens: inTok,
                        outputTokens: outTok,
                        cacheReadTokens: crTok,
                        cacheCreateTokens: ccTok,
                        costUSD: sqlite3_column_double(s, 6),
                        isEstimated: sqlite3_column_int(s, 7) != 0,
                        turns: sqlite3_column_int64(s, 8),
                        cacheSavedUSD: sqlite3_column_double(s, 9),
                        cacheHitRate: cDenom > 0 ? (Double(crTok) / Double(cDenom)) : 0.0
                    ))
                }
                sqlite3_finalize(s)
            }

            return DayDetailBreakdown(day: day, projects: projects, models: models)
        }
    }

    private static func localGregorianCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }

    private static func formatDayKey(_ date: Date, calendar cal: Calendar) -> String {
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        let yStr = y < 1000 ? String(format: "%04d", y) : "\(y)"
        return "\(yStr)-\(m < 10 ? "0" : "")\(m)-\(d < 10 ? "0" : "")\(d)"
    }

    private static func weekdayMon0(fromDayKey dayKey: String, calendar cal: Calendar) -> Int? {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              let date = cal.date(from: DateComponents(year: year, month: month, day: day)) else {
            return nil
        }
        return (cal.component(.weekday, from: date) + 5) % 7
    }

    private func withReadTransaction<T>(_ body: () -> T) -> T {
        let began = (try? exec("BEGIN DEFERRED;")) != nil
        defer {
            if began {
                if (try? exec("COMMIT;")) == nil {
                    try? exec("ROLLBACK;")
                }
            }
        }
        return body()
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            sqlite3_free(errMsg)
            throw NSError(domain: "RollupStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }
}
