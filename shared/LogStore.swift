import Foundation
import SQLite3

/// Tells sqlite3_bind_text to copy the bound string (safe under ARC).
/// SQLITE_STATIC (nil) would assume the pointer stays valid until step/reset,
/// but ARC may release the source NSString before sqlite3_step reads it.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let logQueryProgressHandler:
    @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
        guard let context else { return 0 }
        let handle = Unmanaged<LogQueryHandle>.fromOpaque(context).takeUnretainedValue()
        return handle.shouldInterrupt ? 1 : 0
    }

// MARK: - Error type

enum LogStoreError: Error {
    case openFailed(String)
    case executeFailed(String)
    case sessionsUnavailable
    case cancelled
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted on the main queue after any INSERT/UPDATE/DELETE to the log table.
    static let logStoreDidChange = Notification.Name("ritoras.logStoreDidChange")
}

// MARK: - LogStore

/// SQLite-backed log storage with WAL mode, plain-text search, and a
/// serial-queue deadlock-guard pattern mirroring FileLogger.
///
/// This class is compiled into both the container app and the keyboard extension
/// via the `shared/` glob, but the keyboard never opens the database at runtime
/// (48 MB Jetsam cap). Cancellation handles are used by the container app's
/// debug-log view; FileLogger's keyboard-mode routing does not instantiate this
/// store. All database methods are safe to call from any thread.
///
/// ## LogLine.id mapping
///
/// `LogLine.id` is `Int`. LogStore sets it to `Int(sqliteRowId)` — lossless on
/// 64-bit iOS where `Int == Int64`. FileLogger uses `LogLine.id` as a line-offset
/// index; the two interpretations stay separate because the keyboard uses
/// FileLogger's flat-file path and never loads rows from this store.
final class LogStore {

    // MARK: - Singleton

    static let shared = LogStore()

    func makeQueryCancellationHandle(
        onCancellation: @escaping @Sendable (Double) -> Void
    ) -> LogQueryHandle {
        LogQueryHandle(onCancellation: onCancellation)
    }

    // MARK: - Serial queue & deadlock guard

    private static let queueKey = DispatchSpecificKey<Bool>()
    private let queue = DispatchQueue(label: "ritoras.logstore.write", qos: .utility)

    // MARK: - Database state

    private var db: OpaquePointer?
    private let dbURL: URL?
    /// Set `true` after one corruption-recovery attempt to prevent infinite loops.
    private var didAttemptRecovery = false
    /// Set `true` after WAL/SHM files have been protected (one-shot guard).
    private var didApplyProtectionToWalShm = false
    /// Enabled by the post-migration launch pass so imports are never pruned mid-migration.
    private var automaticRotationChecksEnabled = false
    private static let retainedRowCount: Int64 = 100_000
    private static let rotationThreshold: Int64 = 110_000
    /// An exact count handles gaps left by filtered deletes, and is only needed
    /// at launch and after each 10,000 committed inserts.
    private static let rotationCheckInterval = 10_000
    private var insertsSinceRotationCheck = 0

    // MARK: - Cached prepared statements (finalized in deinit)

    private var insertStmt: OpaquePointer?
    private var sessionsAvailable = false
    private var sessionColumn: String { sessionsAvailable ? "session_id" : "NULL" }

    // MARK: - Diagnostics ring buffer

    private var diagnostics: [String] = []
    private static let diagnosticsCapacity = 64

    // MARK: - Init / Deinit

    private init() {
        queue.setSpecific(key: Self.queueKey, value: true)
        dbURL = Self.resolveURL()

        if dbURL == nil {
            recordDiagnostic("all database destinations unavailable")
        }
    }

    deinit {
        // Finalize cached statements and close the database handle.
        // This runs on whatever thread deinits the singleton (usually main).
        if let stmt = insertStmt {
            sqlite3_finalize(stmt)
        }
        if let db = db {
            sqlite3_close(db)
        }
    }

    // MARK: - URL resolution

    /// Resolves the database path, preferring the app-group container over
    /// the per-process Documents directory (mirrors FileLogger.resolveURL).
    private static func resolveURL() -> URL? {
        let fileName = "ritoras-debug.sqlite"
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedConfig.Defaults.appGroupId
        ) {
            return container.appendingPathComponent(fileName)
        }
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            return docs.appendingPathComponent(fileName)
        }
        return nil
    }

    /// The resolved database URL, or nil if no writable directory was found.
    static var databaseURL: URL? { shared.dbURL }

    // MARK: - Diagnostics

    /// Records an in-memory diagnostic entry using the deadlock-guard pattern.
    private func recordDiagnostic(_ message: String) {
        let entry = "[LogStore] \(message)"
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            diagnostics.append(entry)
            if diagnostics.count > Self.diagnosticsCapacity {
                diagnostics.removeFirst(diagnostics.count - Self.diagnosticsCapacity)
            }
        } else {
            queue.sync {
                self.diagnostics.append(entry)
                if self.diagnostics.count > Self.diagnosticsCapacity {
                    self.diagnostics.removeFirst(self.diagnostics.count - Self.diagnosticsCapacity)
                }
            }
        }
    }

    /// Returns a copy of recent diagnostic entries. Thread-safe.
    func recentDiagnostics(cancellation: LogQueryHandle? = nil) -> [String] {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return [] }
            return Array(diagnostics)
        } else {
            return queue.sync {
                guard cancellation?.canRunQuery ?? true else { return [] }
                return Array(diagnostics)
            }
        }
    }

    // MARK: - Lazy open

    /// Opens (or re-opens) the database, runs pragmas and DDL, and installs
    /// the update hook. No-op after the first successful open.
    private func ensureOpen() {
        guard db == nil else { return }
        guard let url = dbURL else { return }

        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, db != nil else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            recordDiagnostic("open failed (\(rc)): \(msg)")
            db = nil
            return
        }

        // ── Corruption check ────────────────────────────────────
        if !didAttemptRecovery, !quickCheckIsOk() {
            nukeAndRebuild()
            didAttemptRecovery = true

            // Re-open — SQLITE_OPEN_CREATE will recreate the file
            let rc2 = sqlite3_open_v2(url.path, &db, flags, nil)
            guard rc2 == SQLITE_OK, db != nil else {
                let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
                recordDiagnostic("reopen after recovery failed (\(rc2)): \(msg)")
                db = nil
                return
            }
        }

        // ── Pragmas ──────────────────────────────────────────────
        exec("PRAGMA journal_mode=WAL;")       // persists in DB header, set once
        exec("PRAGMA synchronous=NORMAL;")
        exec("PRAGMA busy_timeout=5000;")
        exec("PRAGMA foreign_keys=ON;")
        exec("PRAGMA mmap_size=0;")          // disabled — iOS can revoke mmap'd regions in app-group containers under memory pressure, producing malformed-page reads

        // ── DDL ──────────────────────────────────────────────────
        let createLog = """
        CREATE TABLE IF NOT EXISTS log (
          id INTEGER PRIMARY KEY,
          ts_ns INTEGER NOT NULL,
          level INTEGER NOT NULL,
          component TEXT NOT NULL,
          message TEXT NOT NULL,
          payload_json TEXT,
          raw TEXT NOT NULL
        );
        """
        guard exec(createLog) else { return }

        exec("CREATE INDEX IF NOT EXISTS idx_log_ts ON log(ts_ns DESC);")
        exec("CREATE INDEX IF NOT EXISTS idx_log_level_component_ts ON log(level, component, ts_ns DESC);")

        migrateSchema()
        sessionsAvailable = db.flatMap(readSchemaVersion).map { $0 >= 2 } ?? false

        // ── Update hook ──────────────────────────────────────────
        sqlite3_update_hook(db, Self._updateHookCallback, nil)

        // ── Prepared statements ──────────────────────────────────
        let sessionField = sessionsAvailable ? ", session_id" : ""
        let sessionValue = sessionsAvailable ? ", ?" : ""
        let insertSQL = """
        INSERT INTO log (ts_ns, level, component, message, payload_json, raw\(sessionField))
        VALUES (?, ?, ?, ?, ?, ?\(sessionValue))
        """
        sqlite3_prepare_v2(db, insertSQL, -1, &insertStmt, nil)

        // ── File protection ──────────────────────────────────────
        applyFileProtection()
    }

    // MARK: - Schema migrations

    private static let schemaMigrations: [(version: Int32, sql: String)] = [
        (1, """
        DROP TRIGGER IF EXISTS log_ai;
        DROP TRIGGER IF EXISTS log_ad;
        DROP TABLE IF EXISTS log_fts;
        """),
        (2, """
        ALTER TABLE log ADD COLUMN session_id TEXT;
        CREATE INDEX idx_log_session ON log(session_id, id) WHERE session_id IS NOT NULL;
        CREATE INDEX idx_log_session_time ON log(session_id, ts_ns, id) WHERE session_id IS NOT NULL;
        CREATE TABLE log_session (
          id TEXT PRIMARY KEY NOT NULL,
          kind TEXT NOT NULL,
          started_ns INTEGER,
          ended_ns INTEGER,
          outcome TEXT,
          latest_activity_ns INTEGER NOT NULL
        );
        """),
        (3, """
        DELETE FROM log_session WHERE kind = 'keyboardAppearance';
        """)
    ]

    private func migrateSchema() {
        guard let db = db, let latestVersion = Self.schemaMigrations.last?.version,
              let version = readSchemaVersion(db), version < latestVersion else { return }

        // Don't rebuild the database on migration errors: keep the prior schema usable.
        guard exec("BEGIN IMMEDIATE", recoverOnCorruption: false) else { return }
        var committed = false
        defer {
            if !committed, sqlite3_get_autocommit(db) == 0 {
                exec("ROLLBACK", recoverOnCorruption: false)
            }
        }

        // Re-read under the write lock in case another connection migrated first.
        guard let lockedVersion = readSchemaVersion(db) else { return }
        for migration in Self.schemaMigrations where migration.version > lockedVersion {
            guard exec(migration.sql, recoverOnCorruption: false),
                  exec("PRAGMA user_version = \(migration.version);", recoverOnCorruption: false) else {
                recordDiagnostic("schema migration to version \(migration.version) failed")
                return
            }
        }
        committed = exec("COMMIT", recoverOnCorruption: false)
    }

    private func readSchemaVersion(_ db: OpaquePointer) -> Int32? {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else {
            recordDiagnostic("schema version read failed: \(String(cString: sqlite3_errmsg(db)))")
            return nil
        }
        return sqlite3_column_int(stmt, 0)
    }

    // MARK: - SQL helper

    /// Executes a one-shot SQL statement. Returns true on success.
    @discardableResult
    private func exec(_ sql: String, recoverOnCorruption: Bool = true) -> Bool {
        guard let db = db else { return false }
        var errMsg: UnsafeMutablePointer<Int8>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.flatMap { String(cString: $0) } ?? "unknown error"
            recordDiagnostic("exec failed: \(msg)")
            if let errMsg = errMsg { sqlite3_free(errMsg) }

            // Reactive corruption recovery — single retry, no loop
            if recoverOnCorruption, !didAttemptRecovery {
                let lower = msg.lowercased()
                if lower.contains("malformed") || lower.contains("database disk image") {
                    nukeAndRebuild()
                    didAttemptRecovery = true

                    self.db = nil            // force ensureOpen() to do full re-init
                    ensureOpen()             // restores schema, statements, pragmas and file protection
                    guard let db = self.db else { return false }

                    // Single retry of the original SQL
                    var retryErr: UnsafeMutablePointer<Int8>?
                    let retryRC = sqlite3_exec(db, sql, nil, nil, &retryErr)
                    if retryRC != SQLITE_OK {
                        if let retryErr = retryErr { sqlite3_free(retryErr) }
                    }
                    return retryRC == SQLITE_OK
                }
            }

            return false
        }
        return true
    }

    // MARK: - File protection

    /// Sets `completeUntilFirstUserAuthentication` on the database and its
    /// companion files (WAL, SHM). Called after CREATE DDL and after the
    /// first write (when WAL/SHM first appear).
    private func applyFileProtection() {
        guard let url = dbURL else { return }
        let attrs: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: url.path)
        for ext in ["-wal", "-shm"] {
            let path = url.path + ext
            if FileManager.default.fileExists(atPath: path) {
                try? FileManager.default.setAttributes(attrs, ofItemAtPath: path)
            }
        }
    }

    // MARK: - Corruption detection & recovery

    /// Runs `PRAGMA quick_check` and returns `true` only when the result row
    /// equals `"ok"`. Uses prepare/step/read (not `exec`) because `sqlite3_exec`
    /// may report `SQLITE_OK` even when corruption is present.
    /// - Note: Caller must guarantee `db` is non-nil.
    private func quickCheckIsOk() -> Bool {
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check;", -1, &stmt, nil) == SQLITE_OK,
              let stmt = stmt else {
            return false
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        guard let cStr = sqlite3_column_text(stmt, 0) else { return false }
        return String(cString: cStr) == "ok"
    }

    /// Destructive recovery: finalizes cached statements, closes the database
    /// handle, deletes `.sqlite`/`-wal`/`-shm` files, and records a diagnostic.
    /// The caller is responsible for re-opening via `sqlite3_open_v2`.
    private func nukeAndRebuild() {
        if let stmt = insertStmt {
            sqlite3_finalize(stmt)
            insertStmt = nil
        }
        if let db = db {
            sqlite3_close(db)
            self.db = nil
        }
        guard let url = dbURL else { return }
        let paths = [url.path, url.path + "-wal", url.path + "-shm"]
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
        recordDiagnostic("recovered from corruption — DB rebuilt")
    }

    // MARK: - Update hook callback

    private static let _updateHookCallback: @convention(c) (
        UnsafeMutableRawPointer?,
        Int32,
        UnsafePointer<Int8>?,
        UnsafePointer<Int8>?,
        Int64
    ) -> Void = { _, _, _, table, _ in
        guard let table, strcmp(table, "log") == 0 else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .logStoreDidChange, object: nil)
        }
    }

    // MARK: - LogLevel mapping

    private static func intFromLevel(_ level: LogLevel) -> Int {
        switch level {
        case .debug: return 0
        case .info:  return 1
        case .warn:  return 2
        case .error: return 3
        }
    }

    private static func levelFromInt(_ value: Int32) -> LogLevel {
        switch value {
        case 0: return .debug
        case 1: return .info
        case 2: return .warn
        case 3: return .error
        default: return .debug
        }
    }

    // MARK: - Plain-text search

    private func appendSearchFilters(_ search: String?, sql: inout String, params: inout [QueryParam]) {
        guard let search = search else { return }
        // Bindings use nul-terminated text; a literal NUL cannot occur in stored JSON.
        guard !search.utf8.contains(0) else {
            sql += " AND 0"
            return
        }
        for token in search.split(whereSeparator: { $0.isWhitespace }) {
            let escaped = token
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            sql += " AND raw LIKE ? ESCAPE '\\'"
            params.append(.text("%\(escaped)%"))
        }
    }

    // MARK: - Insert

    struct Entry {
        let level: LogLevel
        let component: LogComponent
        let message: String
        let payload: [String: Any]?
        let raw: String
        let session: LogSessionMetadata?
        let eventTimestampNs: Int64

        init(_ level: LogLevel, _ component: LogComponent, _ message: String,
             payload: [String: Any]?, raw: String, session: LogSessionMetadata? = nil,
             eventTimestamp: Date = Date()) {
            self.level = level
            self.component = component
            self.message = message
            self.payload = payload
            self.raw = raw
            self.session = session
            self.eventTimestampNs = Int64(exactly: (eventTimestamp.timeIntervalSince1970 * 1e9).rounded(.towardZero))
                ?? Int64(Date().timeIntervalSince1970 * 1e9)
        }
    }

    /// Inserts a single log entry wrapped in an explicit BEGIN/COMMIT.
    func insert(_ level: LogLevel, _ component: LogComponent,
                 _ message: String, payload: [String: Any]?, raw: String,
                 session: LogSessionMetadata? = nil, eventTimestamp: Date = Date()) {
        insertBatch(entries: [.init(level, component, message, payload: payload, raw: raw,
                                    session: session, eventTimestamp: eventTimestamp)])
    }

    /// Inserts a batch of log entries in a single transaction.
    func insertBatch(_ entries: [(LogLevel, LogComponent, String, [String: Any]?, String)]) {
        insertBatch(entries: entries.map { .init($0.0, $0.1, $0.2, payload: $0.3, raw: $0.4) })
    }

    func insertBatch(entries: [Entry]) {
        guard !entries.isEmpty else { return }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            _insertBatch(entries)
        } else {
            queue.sync {
                self._insertBatch(entries)
            }
        }
    }

    // MARK: - Insert (internal)

    private func _insertBatch(_ entries: [Entry]) {
        ensureOpen()
        guard let db = db, let stmt = insertStmt else { return }

        if sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) != SQLITE_OK {
            recordDiagnostic("batch begin failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }

        var insertedCount = 0
        var shouldPruneSessions = false
        for entry in entries {
            let result = bindAndStepInsert(stmt: stmt, entry: entry)
            if result == SQLITE_DONE {
                insertedCount += 1
                if sessionsAvailable, let session = entry.session {
                    do {
                        try updateSession(session, eventTimestampNs: entry.eventTimestampNs, db: db)
                        if session.lifecycle != nil { shouldPruneSessions = true }
                    } catch {
                        recordDiagnostic("registry update failed: \(error)")
                    }
                }
            }
        }
        if shouldPruneSessions {
            do { try pruneSessions(db: db) }
            catch { recordDiagnostic("registry prune failed: \(error)") }
        }

        let commitResult = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        if commitResult != SQLITE_OK {
            recordDiagnostic("batch commit failed: \(String(cString: sqlite3_errmsg(db)))")
            if sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK", recoverOnCorruption: false) }
        } else {
            noteInsertedEntries(insertedCount)
        }

        if !didApplyProtectionToWalShm {
            applyFileProtection()
            didApplyProtectionToWalShm = true
        }
    }

    /// Counts committed rows and appends a rotation pass to the serial queue.
    /// Called only from that queue, so existing database requests stay ahead of maintenance.
    private func noteInsertedEntries(_ count: Int) {
        guard automaticRotationChecksEnabled, count > 0 else { return }

        insertsSinceRotationCheck += count
        guard insertsSinceRotationCheck >= Self.rotationCheckInterval else { return }
        insertsSinceRotationCheck %= Self.rotationCheckInterval
        queue.async { self._rotateIfNeeded() }
    }

    /// Binds parameters, steps, resets, and clears. Returns SQLITE_DONE on
    /// success, or the error code on failure.
    private func bindAndStepInsert(stmt: OpaquePointer, entry: Entry) -> Int32 {
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }

        let levelInt = Int32(Self.intFromLevel(entry.level))

        sqlite3_bind_int64(stmt, 1, entry.eventTimestampNs)
        sqlite3_bind_int(stmt, 2, levelInt)

        let componentNS = entry.component.rawValue as NSString
        let messageNS = entry.message as NSString
        let rawNS = entry.raw as NSString

        sqlite3_bind_text(stmt, 3, componentNS.utf8String, -1, SQLITE_TRANSIENT)  // SQLITE_TRANSIENT
        sqlite3_bind_text(stmt, 4, messageNS.utf8String, -1, SQLITE_TRANSIENT)    // SQLITE_TRANSIENT

        if let payload = entry.payload,
           JSONSerialization.isValidJSONObject(payload),
           let payloadData = try? JSONSerialization.data(withJSONObject: payload,
                                                          options: [.sortedKeys]),
           let payloadStr = String(data: payloadData, encoding: .utf8) {
            let payloadNS = payloadStr as NSString
            sqlite3_bind_text(stmt, 5, payloadNS.utf8String, -1, SQLITE_TRANSIENT)  // SQLITE_TRANSIENT
        } else {
            sqlite3_bind_null(stmt, 5)
        }

        sqlite3_bind_text(stmt, 6, rawNS.utf8String, -1, SQLITE_TRANSIENT)  // SQLITE_TRANSIENT
        if sessionsAvailable, let session = entry.session {
            sqlite3_bind_text(stmt, 7, session.id.uuidString, -1, SQLITE_TRANSIENT)
        }

        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            recordDiagnostic("insert step failed: \(rc)")
        }
        return rc
    }

    // MARK: - Session registry

    struct Session: Identifiable {
        let id: UUID
        let kind: LogSessionKind
        let startedNs: Int64
        let endedNs: Int64?
        let outcome: String?
        let latestActivityNs: Int64
    }

    private func updateSession(_ session: LogSessionMetadata, eventTimestampNs: Int64,
                               db: OpaquePointer) throws {
        let kind: LogSessionKind
        let started: QueryParam
        let ended: QueryParam
        let outcome: QueryParam
        switch session.lifecycle {
        case .start(let startKind):
            kind = startKind
            started = .int64(eventTimestampNs)
            ended = .null
            outcome = .null
        case .end(let endKind, let endOutcome):
            kind = endKind
            started = .null
            ended = .int64(eventTimestampNs)
            outcome = endOutcome.map(QueryParam.text) ?? .null
        case nil:
            // A retry or late tail can extend retained evidence, not recreate a registry entry.
            try stepSessionWrite(db, """
                UPDATE log_session SET latest_activity_ns = MAX(latest_activity_ns, ?) WHERE id = ?
                """, [.int64(eventTimestampNs), .text(session.id.uuidString)])
            return
        }

        try stepSessionWrite(db, """
            INSERT INTO log_session (id, kind, started_ns, ended_ns, outcome, latest_activity_ns)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                started_ns = COALESCE(log_session.started_ns, excluded.started_ns),
                ended_ns = COALESCE(log_session.ended_ns, excluded.ended_ns),
                outcome = CASE WHEN log_session.ended_ns IS NULL
                               THEN excluded.outcome ELSE log_session.outcome END,
                latest_activity_ns = MAX(log_session.latest_activity_ns, excluded.latest_activity_ns)
            WHERE log_session.kind = excluded.kind
            """, [.text(session.id.uuidString), .text(kind.rawValue), started, ended, outcome,
                  .int64(eventTimestampNs)])
    }

    private func pruneSessions(db: OpaquePointer) throws {
        // A missing end is not proof of liveness. Give open known starts with recent
        // activity a grace period outside the historical limit.
        let staleBefore = Int64(Date().timeIntervalSince1970 * 1e9) - 86_400_000_000_000
        let kind = LogSessionKind.dictation.rawValue
        try stepSessionWrite(db, """
            DELETE FROM log_session WHERE id IN (
                SELECT id FROM log_session WHERE kind = ? AND started_ns IS NOT NULL
                ORDER BY started_ns DESC, id DESC LIMIT -1 OFFSET 100
            ) AND (ended_ns IS NOT NULL OR latest_activity_ns < ?)
            """, [.text(kind), .int64(staleBefore)])
        try stepSessionWrite(db, """
            DELETE FROM log_session WHERE id IN (
                SELECT id FROM log_session WHERE kind = ? AND started_ns IS NULL
                ORDER BY latest_activity_ns DESC, id DESC LIMIT -1 OFFSET 100
            )
            """, [.text(kind)])
    }

    func sessions(kind: LogSessionKind, cancellation: LogQueryHandle? = nil) throws -> [Session] {
        try withSessionDatabase(cancellation: cancellation) { db in
            try pruneSessions(db: db)
            return try withSessionStatement(db, """
                SELECT id, started_ns, ended_ns, outcome, latest_activity_ns
                FROM log_session WHERE kind = ? AND started_ns IS NOT NULL
                ORDER BY started_ns DESC, id DESC
                """, [.text(kind.rawValue)]) { stmt in
                let result = withCancellationProgressHandler(db: db, cancellation: cancellation) {
                    var sessions: [Session] = []
                    while cancellation?.isCancelled != true {
                        let code = sqlite3_step(stmt)
                        if code == SQLITE_DONE { return Result<[Session], Error>.success(sessions) }
                        guard code == SQLITE_ROW, let id = uuidColumn(stmt, 0) else {
                            return .failure(exportQueryError("session list", db: db, code: code))
                        }
                        let ended = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                            ? nil : sqlite3_column_int64(stmt, 2)
                        let outcome = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                        sessions.append(Session(id: id, kind: kind, startedNs: sqlite3_column_int64(stmt, 1),
                                                endedNs: ended, outcome: outcome,
                                                latestActivityNs: sqlite3_column_int64(stmt, 4)))
                    }
                    return .failure(LogStoreError.cancelled)
                }
                guard let result, cancellation?.isCancelled != true else { throw LogStoreError.cancelled }
                return try result.get()
            }
        }
    }

    private func withSessionDatabase<Value>(
        cancellation: LogQueryHandle?,
        _ operation: (OpaquePointer) throws -> Value
    ) throws -> Value {
        func work() throws -> Value {
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            self.ensureOpen()
            guard let db = self.db else {
                throw LogStoreError.openFailed("SQLite database connection is unavailable")
            }
            guard self.sessionsAvailable else { throw LogStoreError.sessionsUnavailable }
            return try operation(db)
        }
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil { return try work() }
        return try queue.sync(execute: work)
    }

    private func withSessionStatement<Value>(
        _ db: OpaquePointer, _ sql: String, _ params: [QueryParam],
        _ operation: (OpaquePointer) throws -> Value
    ) throws -> Value {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let code = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard code == SQLITE_OK, let stmt else {
            throw exportQueryError("session prepare", db: db, code: code)
        }
        try bindQueryParams(params, to: stmt, db: db)
        return try operation(stmt)
    }

    private func bindQueryParams(_ params: [QueryParam], to stmt: OpaquePointer,
                                 db: OpaquePointer) throws {
        for (index, param) in params.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch param {
            case .int(let value): result = sqlite3_bind_int(stmt, position, value)
            case .int64(let value): result = sqlite3_bind_int64(stmt, position, value)
            case .text(let value): result = sqlite3_bind_text(stmt, position, value, -1, SQLITE_TRANSIENT)
            case .null: result = sqlite3_bind_null(stmt, position)
            }
            guard result == SQLITE_OK else { throw exportQueryError("query bind", db: db, code: result) }
        }
    }

    private func stepSessionWrite(_ db: OpaquePointer, _ sql: String, _ params: [QueryParam]) throws {
        try withSessionStatement(db, sql, params) { stmt in
            let code = sqlite3_step(stmt)
            guard code == SQLITE_DONE else { throw exportQueryError("registry write", db: db, code: code) }
        }
    }

    private func uuidColumn(_ stmt: OpaquePointer, _ column: Int32) -> UUID? {
        sqlite3_column_text(stmt, column).flatMap { UUID(uuidString: String(cString: $0)) }
    }

    // MARK: - Query: Recent

    /// Returns matching log lines ordered by row ID descending by default,
    /// or ascending when requested.
    func recent(limit: Int, beforeId: Int64? = nil,
                levels: Set<LogLevel>? = nil,
                components: Set<LogComponent>? = nil,
                sinceNs: Int64? = nil,
                untilNs: Int64? = nil,
                afterId: Int64? = nil,
                search: String? = nil,
                ascending: Bool = false,
                cancellation: LogQueryHandle? = nil) -> [LogLine] {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return [] }
            return _recent(limit: limit, beforeId: beforeId, levels: levels,
                           components: components, sinceNs: sinceNs, untilNs: untilNs,
                           afterId: afterId, search: search, ascending: ascending,
                           cancellation: cancellation)
        } else {
            return queue.sync {
                guard cancellation?.canRunQuery ?? true else { return [] }
                return self._recent(limit: limit, beforeId: beforeId, levels: levels,
                                    components: components, sinceNs: sinceNs, untilNs: untilNs,
                                    afterId: afterId, search: search, ascending: ascending,
                                    cancellation: cancellation)
            }
        }
    }

    func recent(sessionID: UUID, limit: Int, beforeId: Int64? = nil,
                levels: Set<LogLevel>? = nil, components: Set<LogComponent>? = nil,
                sinceNs: Int64? = nil, untilNs: Int64? = nil, afterId: Int64? = nil,
                search: String? = nil, ascending: Bool = false,
                cancellation: LogQueryHandle? = nil) throws -> [LogLine] {
        try withSessionDatabase(cancellation: cancellation) { _ in
            _recent(limit: limit, beforeId: beforeId, levels: levels, components: components,
                    sinceNs: sinceNs, untilNs: untilNs, afterId: afterId, search: search,
                    ascending: ascending, sessionID: sessionID, cancellation: cancellation)
        }
    }

    private func _recent(limit: Int, beforeId: Int64? = nil,
                         levels: Set<LogLevel>? = nil,
                         components: Set<LogComponent>? = nil,
                         sinceNs: Int64? = nil,
                         untilNs: Int64? = nil,
                         afterId: Int64? = nil,
                         search: String? = nil,
                         ascending: Bool = false,
                         sessionID: UUID? = nil,
                         cancellation: LogQueryHandle? = nil) -> [LogLine] {
        ensureOpen()
        guard let db = db else { return [] }

        // Build SQL
        var sql = """
        SELECT id, ts_ns, level, component, message, payload_json, raw, \(sessionColumn)
        FROM log WHERE 1=1
        """
        var params: [QueryParam] = []
        appendSessionFilter(sessionID, sql: &sql, params: &params)

        if let beforeId = beforeId {
            sql += " AND id < ?"
            params.append(.int64(beforeId))
        }
        if let afterId = afterId {
            sql += " AND id > ?"
            params.append(.int64(afterId))
        }
        appendLogFilters(levels: levels, components: components, sinceNs: sinceNs, untilNs: untilNs,
                         search: search, sql: &sql, params: &params)

        sql += ascending ? " ORDER BY id ASC LIMIT ?" : " ORDER BY id DESC LIMIT ?"
        params.append(.int(Int32(limit)))

        return executeLogLineQuery(db: db, sql: sql, params: params, cancellation: cancellation)
    }

    private func withCancellationProgressHandler<Value>(
        db: OpaquePointer,
        cancellation: LogQueryHandle?,
        operation: () -> Value
    ) -> Value? {
        guard let cancellation else { return operation() }
        guard cancellation.beginStepLoop() else { return nil }

        // SQLite invokes this callback while stepping on the store's serial queue.
        // The handle's locked epoch is the only state shared with the cancelling thread.
        sqlite3_progress_handler(
            db,
            1_000,
            logQueryProgressHandler,
            Unmanaged.passUnretained(cancellation).toOpaque()
        )
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            cancellation.endStepLoop()
        }
        return operation()
    }

    /// Executes the built SQL and returns LogLine objects.
    private func executeLogLineQuery(db: OpaquePointer, sql: String,
                                     params: [QueryParam],
                                     cancellation: LogQueryHandle?) -> [LogLine] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
            recordDiagnostic("log query prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return []
        }
        defer { sqlite3_finalize(stmt) }

        // Bind parameters
        for (i, param) in params.enumerated() {
            let idx = Int32(i + 1)
            switch param {
            case .int(let val):
                sqlite3_bind_int(stmt, idx, val)
            case .int64(let val):
                sqlite3_bind_int64(stmt, idx, val)
            case .text(let val):
                let ns = val as NSString
                sqlite3_bind_text(stmt, idx, ns.utf8String, -1, SQLITE_TRANSIENT)   // SQLITE_TRANSIENT
            case .null:
                sqlite3_bind_null(stmt, idx)
            }
        }

        let results = withCancellationProgressHandler(db: db, cancellation: cancellation) {
            var lines: [LogLine] = []
            while true {
                let stepCode = sqlite3_step(stmt)
                if stepCode == SQLITE_ROW {
                    lines.append(logLine(from: stmt))
                } else if stepCode == SQLITE_DONE {
                    break
                } else {
                    if cancellation?.isCancelled != true {
                        recordDiagnostic("log query step failed: \(stepCode)")
                    }
                    break
                }
            }
            return lines
        }

        guard cancellation?.isCancelled != true else { return [] }
        return results ?? []
    }

    private func logLine(from stmt: OpaquePointer) -> LogLine {
        let rowId = sqlite3_column_int64(stmt, 0)
        let tsNs = sqlite3_column_int64(stmt, 1)
        let levelInt = sqlite3_column_int(stmt, 2)
        let componentStr: String = {
            guard let cStr = sqlite3_column_text(stmt, 3) else { return "" }
            return String(cString: cStr)
        }()
        let message: String = {
            guard let cStr = sqlite3_column_text(stmt, 4) else { return "" }
            return String(cString: cStr)
        }()
        let payloadStr: String? = {
            guard sqlite3_column_type(stmt, 5) != SQLITE_NULL,
                  let cStr = sqlite3_column_text(stmt, 5) else { return nil }
            return String(cString: cStr)
        }()
        let raw: String = {
            guard let cStr = sqlite3_column_text(stmt, 6) else { return "" }
            return String(cString: cStr)
        }()

        let level = Self.levelFromInt(levelInt)
        let component = LogComponent(rawValue: componentStr)
        let timestamp = Date(timeIntervalSince1970: TimeInterval(tsNs) / 1_000_000_000)

        let payload: [String: Any]? = payloadStr.flatMap { str in
            guard let data = str.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return obj
        }

        return LogLine(
            id: Int(rowId),
            raw: raw,
            level: level,
            component: component,
            timestamp: timestamp,
            message: message,
            payload: payload,
            rowId: rowId,
            sessionID: uuidColumn(stmt, 7),
            eventTimestampNs: tsNs
        )
    }

    /// Returns every log line in the inclusive timestamp range, oldest first.
    func exportRange(sinceNs: Int64,
                     untilNs: Int64,
                     cancellation: LogQueryHandle? = nil) throws -> [LogLine] {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            return try _exportRange(sinceNs: sinceNs, untilNs: untilNs,
                                    cancellation: cancellation)
        } else {
            return try queue.sync {
                guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
                return try self._exportRange(sinceNs: sinceNs, untilNs: untilNs,
                                             cancellation: cancellation)
            }
        }
    }

    /// Returns every retained line for this UUID in the inclusive timestamp range.
    func exportRange(sessionID: UUID, sinceNs: Int64, untilNs: Int64,
                     cancellation: LogQueryHandle? = nil) throws -> [LogLine] {
        try withSessionDatabase(cancellation: cancellation) { _ in
            try _exportRange(sinceNs: sinceNs, untilNs: untilNs, sessionID: sessionID,
                             cancellation: cancellation)
        }
    }

    private func _exportRange(sinceNs: Int64,
                              untilNs: Int64,
                              sessionID: UUID? = nil,
                              cancellation: LogQueryHandle?) throws -> [LogLine] {
        ensureOpen()
        guard let db = db else {
            throw LogStoreError.openFailed("SQLite database connection is unavailable")
        }

        var sql = """
        SELECT id, ts_ns, level, component, message, payload_json, raw, \(sessionColumn)
        FROM log
        WHERE ts_ns >= ? AND ts_ns <= ?
        """
        var params: [QueryParam] = [.int64(sinceNs), .int64(untilNs)]
        appendSessionFilter(sessionID, sql: &sql, params: &params)
        sql += " ORDER BY ts_ns ASC, id ASC"
        var stmt: OpaquePointer?
        let prepareCode = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareCode == SQLITE_OK, let preparedStatement = stmt else {
            let error = exportQueryError("range export prepare", db: db, code: prepareCode)
            if let stmt { sqlite3_finalize(stmt) }
            throw error
        }
        defer { sqlite3_finalize(preparedStatement) }

        try bindQueryParams(params, to: preparedStatement, db: db)

        let queryResult = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation
        ) {
            var results: [LogLine] = []
            while true {
                let stepCode = sqlite3_step(preparedStatement)
                if stepCode == SQLITE_ROW {
                    results.append(logLine(from: preparedStatement))
                } else if stepCode == SQLITE_DONE {
                    return Result<[LogLine], Error>.success(results)
                } else {
                    return .failure(exportQueryError("range export step", db: db, code: stepCode))
                }
            }
        }
        guard let queryResult, cancellation?.isCancelled != true else {
            throw LogStoreError.cancelled
        }
        return try queryResult.get()
    }

    /// Writes exact retained raw rows as NDJSON, ordered by event time then row ID.
    /// Publishes a new destination only after the snapshot is fully written.
    @discardableResult
    func exportSession(sessionID: UUID, to destination: URL,
                       cancellation: LogQueryHandle? = nil) throws -> Int {
        try withSessionDatabase(cancellation: cancellation) { db in
            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".session-\(UUID().uuidString).tmp")
            let files = FileManager.default
            guard files.createFile(atPath: temporary.path, contents: nil,
                                   attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
                throw LogStoreError.executeFailed("Could not create session export file")
            }
            defer {
                if files.fileExists(atPath: temporary.path) {
                    do { try files.removeItem(at: temporary) }
                    catch { recordDiagnostic("session export cleanup failed: \(error.localizedDescription)") }
                }
            }

            let output = try FileHandle(forWritingTo: temporary)
            var needsClose = true
            defer {
                if needsClose { try? output.close() }
            }
            guard exec("BEGIN", recoverOnCorruption: false) else {
                throw exportQueryError("session snapshot begin", db: db, code: sqlite3_errcode(db))
            }
            defer {
                if sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK", recoverOnCorruption: false) }
            }
            let count = try writeSessionPages(db: db, sessionID: sessionID, output: output,
                                              cancellation: cancellation)
            needsClose = false
            try output.close()
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            guard exec("COMMIT", recoverOnCorruption: false) else {
                throw exportQueryError("session snapshot commit", db: db, code: sqlite3_errcode(db))
            }
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            try files.moveItem(at: temporary, to: destination)
            return count
        }
    }

    private func writeSessionPages(db: OpaquePointer, sessionID: UUID, output: FileHandle,
                                   cancellation: LogQueryHandle?) throws -> Int {
        let pageSize = 256
        var cursor: (timestamp: Int64, id: Int64)?
        var total = 0
        repeat {
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            var sql = "SELECT ts_ns, id, CAST(raw AS BLOB) FROM log WHERE session_id = ?"
            var params: [QueryParam] = [.text(sessionID.uuidString)]
            if let cursor {
                sql += " AND (ts_ns, id) > (?, ?)"
                params += [.int64(cursor.timestamp), .int64(cursor.id)]
            }
            sql += " ORDER BY ts_ns ASC, id ASC LIMIT ?"
            params.append(.int(Int32(pageSize)))
            let count = try withSessionStatement(db, sql, params) { stmt in
                let result = withCancellationProgressHandler(db: db, cancellation: cancellation) {
                    Result<Int, Error> {
                        var count = 0
                        while cancellation?.isCancelled != true {
                            let code = sqlite3_step(stmt)
                            if code == SQLITE_DONE { return count }
                            guard code == SQLITE_ROW else {
                                throw exportQueryError("session export step", db: db, code: code)
                            }
                            let size = Int(sqlite3_column_bytes(stmt, 2))
                            var line = sqlite3_column_blob(stmt, 2).map { Data(bytes: $0, count: size) } ?? Data()
                            line.append(0x0A)
                            try output.write(contentsOf: line)
                            cursor = (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1))
                            count += 1
                        }
                        throw LogStoreError.cancelled
                    }
                }
                guard let result, cancellation?.isCancelled != true else { throw LogStoreError.cancelled }
                return try result.get()
            }
            total += count
            if count < pageSize { return total }
        } while true
    }

    // MARK: - Query: Count

    /// Returns the number of matching log entries.
    func count(levels: Set<LogLevel>? = nil,
               components: Set<LogComponent>? = nil,
               sinceNs: Int64? = nil,
               untilNs: Int64? = nil,
               search: String? = nil,
               cancellation: LogQueryHandle? = nil) -> Int {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return 0 }
            return _count(levels: levels, components: components,
                          sinceNs: sinceNs, untilNs: untilNs, search: search,
                          cancellation: cancellation)
        } else {
            return queue.sync {
                guard cancellation?.canRunQuery ?? true else { return 0 }
                return self._count(levels: levels, components: components,
                                   sinceNs: sinceNs, untilNs: untilNs, search: search,
                                   cancellation: cancellation)
            }
        }
    }

    func count(sessionID: UUID, levels: Set<LogLevel>? = nil,
               components: Set<LogComponent>? = nil, sinceNs: Int64? = nil,
               untilNs: Int64? = nil, search: String? = nil,
               cancellation: LogQueryHandle? = nil) throws -> Int {
        try withSessionDatabase(cancellation: cancellation) { _ in
            _count(levels: levels, components: components, sinceNs: sinceNs, untilNs: untilNs,
                   search: search, sessionID: sessionID, cancellation: cancellation)
        }
    }

    private func appendSessionFilter(_ sessionID: UUID?, sql: inout String, params: inout [QueryParam]) {
        guard let sessionID else { return }
        sql += " AND session_id = ?"
        params.append(.text(sessionID.uuidString))
    }

    private func appendLogFilters(levels: Set<LogLevel>?, components: Set<LogComponent>?,
                                  sinceNs: Int64?, untilNs: Int64?, search: String?,
                                  sql: inout String, params: inout [QueryParam]) {
        if let levels = levels, !levels.isEmpty {
            let placeholders = levels.map { _ in "?" }.joined(separator: ",")
            sql += " AND level IN (\(placeholders))"
            for level in levels {
                params.append(.int(Int32(Self.intFromLevel(level))))
            }
        }
        if let components = components, !components.isEmpty {
            let placeholders = components.map { _ in "?" }.joined(separator: ",")
            sql += " AND component IN (\(placeholders))"
            for comp in components {
                params.append(.text(comp.rawValue))
            }
        }
        if let sinceNs = sinceNs {
            sql += " AND ts_ns >= ?"
            params.append(.int64(sinceNs))
        }
        if let untilNs = untilNs {
            sql += " AND ts_ns <= ?"
            params.append(.int64(untilNs))
        }
        appendSearchFilters(search, sql: &sql, params: &params)
    }

    private func _count(levels: Set<LogLevel>? = nil,
                        components: Set<LogComponent>? = nil,
                        sinceNs: Int64? = nil,
                        untilNs: Int64? = nil,
                        search: String? = nil,
                        sessionID: UUID? = nil,
                        cancellation: LogQueryHandle? = nil) -> Int {
        ensureOpen()
        guard let db = db else { return 0 }

        var sql = "SELECT COUNT(*) FROM log WHERE 1=1"
        var params: [QueryParam] = []
        appendSessionFilter(sessionID, sql: &sql, params: &params)
        appendLogFilters(levels: levels, components: components, sinceNs: sinceNs, untilNs: untilNs,
                         search: search, sql: &sql, params: &params)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
            recordDiagnostic("count prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            return 0
        }
        defer { sqlite3_finalize(stmt) }

        for (i, param) in params.enumerated() {
            let idx = Int32(i + 1)
            switch param {
            case .int(let val):
                sqlite3_bind_int(stmt, idx, val)
            case .int64(let val):
                sqlite3_bind_int64(stmt, idx, val)
            case .text(let val):
                let ns = val as NSString
                sqlite3_bind_text(stmt, idx, ns.utf8String, -1, SQLITE_TRANSIENT)
            case .null:
                sqlite3_bind_null(stmt, idx)
            }
        }

        guard let stepCode = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation,
            operation: { sqlite3_step(stmt) }
        ), stepCode == SQLITE_ROW else {
            return 0
        }
        guard cancellation?.isCancelled != true else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Returns the entry count and summed raw-line UTF-8 bytes for an inclusive range.
    func rangeCountAndRawBytes(
        sinceNs: Int64,
        untilNs: Int64,
        cancellation: LogQueryHandle? = nil
    ) throws -> (count: Int, estimatedBytes: Int64) {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            return try _rangeCountAndRawBytes(sinceNs: sinceNs, untilNs: untilNs,
                                              cancellation: cancellation)
        } else {
            return try queue.sync {
                guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
                return try self._rangeCountAndRawBytes(
                    sinceNs: sinceNs,
                    untilNs: untilNs,
                    cancellation: cancellation
                )
            }
        }
    }

    /// Returns the count and raw UTF-8 bytes for one UUID in the inclusive range.
    func rangeCountAndRawBytes(
        sessionID: UUID,
        sinceNs: Int64,
        untilNs: Int64,
        cancellation: LogQueryHandle? = nil
    ) throws -> (count: Int, estimatedBytes: Int64) {
        try withSessionDatabase(cancellation: cancellation) { _ in
            try _rangeCountAndRawBytes(sinceNs: sinceNs, untilNs: untilNs, sessionID: sessionID,
                                       cancellation: cancellation)
        }
    }

    private func _rangeCountAndRawBytes(
        sinceNs: Int64,
        untilNs: Int64,
        sessionID: UUID? = nil,
        cancellation: LogQueryHandle?
    ) throws -> (count: Int, estimatedBytes: Int64) {
        ensureOpen()
        guard let db = db else {
            throw LogStoreError.openFailed("SQLite database connection is unavailable")
        }

        var sql = """
        SELECT COUNT(*), COALESCE(SUM(LENGTH(CAST(raw AS BLOB))), 0)
        FROM log
        WHERE ts_ns >= ? AND ts_ns <= ?
        """
        var params: [QueryParam] = [.int64(sinceNs), .int64(untilNs)]
        appendSessionFilter(sessionID, sql: &sql, params: &params)
        var stmt: OpaquePointer?
        let prepareCode = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareCode == SQLITE_OK, let preparedStatement = stmt else {
            let error = exportQueryError("range count prepare", db: db, code: prepareCode)
            if let stmt { sqlite3_finalize(stmt) }
            throw error
        }
        defer { sqlite3_finalize(preparedStatement) }

        try bindQueryParams(params, to: preparedStatement, db: db)

        let rowCode = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation
        ) {
            sqlite3_step(preparedStatement)
        }
        guard let rowCode, cancellation?.isCancelled != true else {
            throw LogStoreError.cancelled
        }
        guard rowCode == SQLITE_ROW else {
            throw exportQueryError("range count step", db: db, code: rowCode)
        }
        let result = (
            count: Int(sqlite3_column_int64(preparedStatement, 0)),
            estimatedBytes: sqlite3_column_int64(preparedStatement, 1)
        )
        let completionCode = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation
        ) {
            sqlite3_step(preparedStatement)
        }
        guard let completionCode, cancellation?.isCancelled != true else {
            throw LogStoreError.cancelled
        }
        guard completionCode == SQLITE_DONE else {
            throw exportQueryError("range count completion", db: db, code: completionCode)
        }
        return result
    }

    private func exportQueryError(_ operation: String,
                                  db: OpaquePointer,
                                  code: Int32) -> LogStoreError {
        LogStoreError.executeFailed(
            "\(operation) failed (\(code)): \(String(cString: sqlite3_errmsg(db)))"
        )
    }

    // MARK: - Clear

    /// Deletes all rows from the log table.
    func clear() throws {
        try performClear(cancellation: nil)
    }

    func clear(cancellation: LogQueryHandle) throws {
        try performClear(cancellation: cancellation)
    }

    private func performClear(cancellation: LogQueryHandle?) throws {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return }
            try _clear(cancellation: cancellation)
        } else {
            try queue.sync {
                guard cancellation?.canRunQuery ?? true else { return }
                try self._clear(cancellation: cancellation)
            }
        }
    }

    private func _clear(cancellation: LogQueryHandle?) throws {
        ensureOpen()
        guard let db = db else { return }
        if sessionsAvailable {
            guard exec("BEGIN IMMEDIATE", recoverOnCorruption: false) else {
                throw exportQueryError("clear begin", db: db, code: sqlite3_errcode(db))
            }
            defer {
                if sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK", recoverOnCorruption: false) }
            }
            let deleted = withCancellationProgressHandler(db: db, cancellation: cancellation) {
                exec("DELETE FROM log; DELETE FROM log_session;", recoverOnCorruption: false)
            }
            guard cancellation?.isCancelled != true else { throw LogStoreError.cancelled }
            guard deleted == true, exec("COMMIT", recoverOnCorruption: false) else {
                throw exportQueryError("clear", db: db, code: sqlite3_errcode(db))
            }
            return
        }
        guard withCancellationProgressHandler(
            db: db,
            cancellation: cancellation,
            operation: { exec("DELETE FROM log;") }
        ) == true else {
            if cancellation?.isCancelled == true { throw LogStoreError.cancelled }
            throw LogStoreError.executeFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - Rotate

    /// Trims to the retention target once the log exceeds the rotation threshold,
    /// then runs a passive WAL checkpoint. The first call also
    /// enables asynchronous in-session checks; call it after migration completes.
    func rotateIfNeeded() {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            _rotateIfNeeded()
            automaticRotationChecksEnabled = true
        } else {
            queue.sync {
                self._rotateIfNeeded()
                self.automaticRotationChecksEnabled = true
            }
        }
    }

    private func _rotateIfNeeded() {
        ensureOpen()
        guard let db = db else { return }

        var countStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM log", -1, &countStmt, nil) == SQLITE_OK else {
            recordDiagnostic("rotate count failed: \(String(cString: sqlite3_errmsg(db)))")
            return
        }
        guard sqlite3_step(countStmt) == SQLITE_ROW else {
            recordDiagnostic("rotate count step failed: \(String(cString: sqlite3_errmsg(db)))")
            sqlite3_finalize(countStmt)
            return
        }
        let rowCount = sqlite3_column_int64(countStmt, 0)
        sqlite3_finalize(countStmt)

        guard rowCount > Self.rotationThreshold else { return }

        let deleteSQL = """
        DELETE FROM log WHERE id <= (
            SELECT id FROM log ORDER BY id DESC LIMIT 1 OFFSET \(Self.retainedRowCount)
        )
        """
        guard exec(deleteSQL) else { return }

        // Passive checkpoint
        exec("PRAGMA wal_checkpoint(PASSIVE);")
    }

    // MARK: - Delete

    /// Deletes rows matching the given filters. Returns the number of rows deleted.
    /// A nil selection is unrestricted; an empty selection or component set matches nothing.
    func deleteFiltered(levels: Set<LogLevel>? = nil,
                        components: Set<LogComponent>? = nil,
                        sinceNs: Int64? = nil,
                        untilNs: Int64? = nil,
                        search: String? = nil,
                        selectedRowIDs: Set<Int64>? = nil,
                        cancellation: LogQueryHandle? = nil) throws -> Int {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return 0 }
            return try _deleteFiltered(levels: levels, components: components,
                                       sinceNs: sinceNs, untilNs: untilNs, search: search,
                                       selectedRowIDs: selectedRowIDs,
                                       cancellation: cancellation)
        } else {
            return try queue.sync {
                guard cancellation?.canRunQuery ?? true else { return 0 }
                return try self._deleteFiltered(levels: levels, components: components,
                                                sinceNs: sinceNs, untilNs: untilNs, search: search,
                                                selectedRowIDs: selectedRowIDs,
                                                cancellation: cancellation)
            }
        }
    }

    /// Deletes only rows in this UUID intersected with the supplied filters and selection.
    /// With no filters or selection, deletes all log rows for the UUID, not its registry entry.
    func deleteFiltered(sessionID: UUID, levels: Set<LogLevel>? = nil,
                        components: Set<LogComponent>? = nil, sinceNs: Int64? = nil,
                        untilNs: Int64? = nil, search: String? = nil,
                        selectedRowIDs: Set<Int64>? = nil,
                        cancellation: LogQueryHandle? = nil) throws -> Int {
        try withSessionDatabase(cancellation: cancellation) { db in
            try deleteFilteredRows(db: db, sessionID: sessionID, levels: levels, components: components,
                                   sinceNs: sinceNs, untilNs: untilNs, search: search,
                                   selectedRowIDs: selectedRowIDs, cancellation: cancellation)
        }
    }

    private func _deleteFiltered(levels: Set<LogLevel>?, components: Set<LogComponent>?,
                                 sinceNs: Int64?, untilNs: Int64?, search: String?,
                                 selectedRowIDs: Set<Int64>?,
                                 cancellation: LogQueryHandle?) throws -> Int {
        ensureOpen()
        guard let db = db else { return 0 }
        return try deleteFilteredRows(db: db, sessionID: nil, levels: levels, components: components,
                                      sinceNs: sinceNs, untilNs: untilNs, search: search,
                                      selectedRowIDs: selectedRowIDs, cancellation: cancellation)
    }

    private func deleteFilteredRows(db: OpaquePointer, sessionID: UUID?, levels: Set<LogLevel>?,
                                    components: Set<LogComponent>?, sinceNs: Int64?, untilNs: Int64?,
                                    search: String?, selectedRowIDs: Set<Int64>?,
                                    cancellation: LogQueryHandle?) throws -> Int {
        guard components?.isEmpty != true, selectedRowIDs?.isEmpty != true else { return 0 }
        var sql = "DELETE FROM log WHERE 1=1"
        var params: [QueryParam] = []
        appendSessionFilter(sessionID, sql: &sql, params: &params)
        appendLogFilters(levels: levels, components: components, sinceNs: sinceNs, untilNs: untilNs,
                         search: search, sql: &sql, params: &params)
        return try deleteLogRows(db: db, sql: sql, params: params, selectedRowIDs: selectedRowIDs,
                                 cancellation: cancellation)
    }

    private func deleteLogRows(db: OpaquePointer, sql: String, params: [QueryParam],
                               selectedRowIDs: Set<Int64>? = nil,
                               cancellation: LogQueryHandle?) throws -> Int {
        func deleteBatch(_ sql: String, _ params: [QueryParam]) throws -> Int {
            guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
            return try withSessionStatement(db, sql, params) { stmt in
                let code = withCancellationProgressHandler(db: db, cancellation: cancellation) {
                    sqlite3_step(stmt)
                }
                guard let code, cancellation?.isCancelled != true else { throw LogStoreError.cancelled }
                guard code == SQLITE_DONE else { throw exportQueryError("delete step", db: db, code: code) }
                return Int(sqlite3_changes(db))
            }
        }

        guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
        guard exec("BEGIN IMMEDIATE", recoverOnCorruption: false) else {
            throw exportQueryError("delete begin", db: db, code: sqlite3_errcode(db))
        }
        defer {
            if sqlite3_get_autocommit(db) == 0 { exec("ROLLBACK", recoverOnCorruption: false) }
        }
        var count = 0
        if let selectedRowIDs {
            let batchSize = 256
            var selection = selectedRowIDs.makeIterator()
            // Keep every selection batch in one transaction so failure cannot leave a partial deletion.
            while true {
                var ids: [QueryParam] = []
                while ids.count < batchSize, let id = selection.next() {
                    ids.append(.int64(id))
                }
                guard !ids.isEmpty else { break }
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                count += try deleteBatch(sql + " AND id IN (\(placeholders))", params + ids)
            }
        } else {
            count = try deleteBatch(sql, params)
        }
        guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
        guard exec("COMMIT", recoverOnCorruption: false) else {
            throw exportQueryError("delete commit", db: db, code: sqlite3_errcode(db))
        }
        _ = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation,
            operation: { exec("PRAGMA wal_checkpoint(PASSIVE);", recoverOnCorruption: false) }
        )
        return count
    }

    /// Deletes only rows for this UUID strictly older than the cutoff.
    func deleteOlderThan(sessionID: UUID, tsNs: Int64,
                         cancellation: LogQueryHandle? = nil) throws -> Int {
        try withSessionDatabase(cancellation: cancellation) { db in
            var sql = "DELETE FROM log WHERE ts_ns < ?"
            var params: [QueryParam] = [.int64(tsNs)]
            appendSessionFilter(sessionID, sql: &sql, params: &params)
            return try deleteLogRows(db: db, sql: sql, params: params, cancellation: cancellation)
        }
    }

    /// Deletes rows with ts_ns older than the given cutoff. Returns count deleted.
    func deleteOlderThan(tsNs: Int64,
                         cancellation: LogQueryHandle? = nil) throws -> Int {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            guard cancellation?.canRunQuery ?? true else { return 0 }
            return try _deleteOlderThan(tsNs: tsNs, cancellation: cancellation)
        } else {
            return try queue.sync {
                guard cancellation?.canRunQuery ?? true else { return 0 }
                return try self._deleteOlderThan(tsNs: tsNs, cancellation: cancellation)
            }
        }
    }

    private func _deleteOlderThan(tsNs: Int64,
                                  cancellation: LogQueryHandle?) throws -> Int {
        ensureOpen()
        guard let db = db else { return 0 }

        let sql = "DELETE FROM log WHERE ts_ns < ?"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt = stmt else {
            recordDiagnostic("deleteOlderThan prepare failed: \(String(cString: sqlite3_errmsg(db)))")
            throw LogStoreError.executeFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, tsNs)

        guard let stepCode = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation,
            operation: { sqlite3_step(stmt) }
        ), stepCode == SQLITE_DONE else {
            if cancellation?.isCancelled == true { throw LogStoreError.cancelled }
            recordDiagnostic("deleteOlderThan step failed: \(String(cString: sqlite3_errmsg(db)))")
            throw LogStoreError.executeFailed(String(cString: sqlite3_errmsg(db)))
        }

        guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
        let count = Int(sqlite3_changes(db))
        _ = withCancellationProgressHandler(
            db: db,
            cancellation: cancellation,
            operation: { exec("PRAGMA wal_checkpoint(PASSIVE);") }
        )
        guard cancellation?.canRunQuery ?? true else { throw LogStoreError.cancelled }
        return count
    }
}

// MARK: - Query parameter enum (internal)

private enum QueryParam {
    case null
    case int(Int32)
    case int64(Int64)
    case text(String)
}
