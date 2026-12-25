import Foundation
import SQLite3

private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class Store {
    private var db: OpaquePointer?
    private let writable: Bool
    static let schema: Int32 = 3
    private static let optimizeLock = NSLock()
    private static var optimized = 0.0
    private var statements: [String: OpaquePointer] = [:]
    private let cacheLock = NSLock()

    init?(readonly: Bool = false, path: String = Paths.db) {
        // A WAL database may have no -shm after a clean shutdown. SQLite needs
        // permission to recreate it even for a query-only connection.
        let flags = readonly ? SQLITE_OPEN_READWRITE : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        writable = !readonly
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        sqlite3_busy_timeout(db, 5000)
        if readonly { exec("PRAGMA query_only=ON") }
        else {
            exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
            migrate()
        }
    }

    // Each step runs once per database, recorded in user_version. Databases made before versioning
    // may already have some columns, so those are checked rather than assumed.
    private func migrate() {
        var version: Int32 = 0
        run("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
        guard version < Self.schema else { return }
        exec("""
        CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, path TEXT UNIQUE, name TEXT, kind INT,
            mtime REAL, size INT, state INT, snippet TEXT);
        CREATE TABLE IF NOT EXISTS vecs(file_id INT, src INT, v BLOB);
        CREATE INDEX IF NOT EXISTS vecs_file ON vecs(file_id);
        CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v BLOB);
        CREATE TABLE IF NOT EXISTS picks(q TEXT, key TEXT, n INT, t REAL, PRIMARY KEY(q, key));
        CREATE TABLE IF NOT EXISTS habits(key TEXT, ctx TEXT, hour INT, w REAL, t REAL, PRIMARY KEY(key, ctx, hour));
        CREATE VIRTUAL TABLE IF NOT EXISTS content USING fts5(file_id UNINDEXED, body, src UNINDEXED, loc UNINDEXED, tokenize='unicode61 remove_diacritics 2');
        """)
        func add(_ table: String, _ column: String, _ type: String) {
            var has = false
            run("SELECT 1 FROM pragma_table_info(?) WHERE name=?", [table, column]) { _ in has = true }
            if !has { exec("ALTER TABLE \(table) ADD COLUMN \(column) \(type)") }
        }
        add("files", "textIndexed", "INT DEFAULT 0")
        add("files", "sourceRevision", "TEXT DEFAULT ''")
        add("vecs", "loc", "REAL DEFAULT 0")
        // 2: a file's passages are found through this index. FTS5 keeps file_id in its content table
        // without one, so every delete or re-read of one file's text scanned all stored text (hundreds of MB).
        exec("CREATE INDEX IF NOT EXISTS content_file ON content_content(c0)")
        // Invalidate even if a writer exits between a file commit and its generation notification.
        let last = Kind.folder.rawValue
        exec("CREATE INDEX IF NOT EXISTS nonfiles ON files(id) WHERE kind > \(last)")
        exec("INSERT OR IGNORE INTO meta VALUES('fileStamp',randomblob(16))")
        for (op, event, condition) in [("add", "INSERT", "NEW.kind <= \(last)"),
                                       ("remove", "DELETE", "OLD.kind <= \(last)"),
                                       ("change", "UPDATE OF id,path,name,kind,mtime,size", "OLD.kind <= \(last) OR NEW.kind <= \(last)")] {
            exec("""
                CREATE TRIGGER IF NOT EXISTS names_\(op) AFTER \(event) ON files WHEN \(condition)
                BEGIN UPDATE meta SET v=randomblob(16) WHERE k='fileStamp'; END;
                """)
        }
        exec("PRAGMA user_version=\(Self.schema)")
    }

    deinit {
        // keeps query plans current; at most hourly, since every short-lived writer closes here
        if writable {
            let now = Date().timeIntervalSince1970
            Self.optimizeLock.lock()
            let due = now - Self.optimized > 3600
            if due { Self.optimized = now }
            Self.optimizeLock.unlock()
            if due { exec("PRAGMA analysis_limit=400; PRAGMA optimize;") }
        }
        for st in statements.values { sqlite3_finalize(st) }
        sqlite3_close(db)
    }

    func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK, let err {
            let m = String(cString: err)
            // BEGIN/COMMIT pairs on a connection already in or out of a transaction are harmless
            if !m.contains("within a transaction") && !m.contains("no transaction is active") { log("sqlite: \(m) in \(sql.prefix(80))") }
        }
        sqlite3_free(err)
    }

    // binds Int/Int64/Double/String/Data; calls row for each result row
    func run(_ sql: String, _ args: [Any] = [], row: ((OpaquePointer) -> Void)? = nil) {
        scan(sql, args, until: nil, row: row)
    }

    @discardableResult
    func scan(_ sql: String, _ args: [Any], until stop: (() -> Bool)?, row: ((OpaquePointer) -> Void)?) -> Bool {
        // a cached statement is taken out while it runs, so a nested run of the same SQL prepares its own
        cacheLock.lock()
        var st = statements.removeValue(forKey: sql)
        cacheLock.unlock()
        if st == nil, sqlite3_prepare_v2(db, sql, -1, &st, nil) != SQLITE_OK || st == nil {
            log("sqlite prepare: \(String(cString: sqlite3_errmsg(db))) in \(sql.prefix(80))")
            sqlite3_finalize(st)
            return false
        }
        guard let st else { return false }
        defer {
            sqlite3_reset(st)
            sqlite3_clear_bindings(st)
            cacheLock.lock()
            if statements[sql] == nil, statements.count < 64 { statements[sql] = st } else { sqlite3_finalize(st) }
            cacheLock.unlock()
        }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case let v as Int: sqlite3_bind_int64(st, n, Int64(v))
            case let v as Int64: sqlite3_bind_int64(st, n, v)
            case let v as Double: sqlite3_bind_double(st, n, v)
            case let v as String: sqlite3_bind_text(st, n, v, -1, TRANSIENT)
            case let v as Data:
                _ = v.withUnsafeBytes { sqlite3_bind_blob(st, n, $0.baseAddress, Int32(v.count), TRANSIENT) }
            default: sqlite3_bind_null(st, n)
            }
        }
        var rc = sqlite3_step(st)
        while rc == SQLITE_ROW {
            row?(st)
            if stop?() == true { return true }
            rc = sqlite3_step(st)
        }
        if rc != SQLITE_DONE, rc != SQLITE_INTERRUPT { log("sqlite step: \(String(cString: sqlite3_errmsg(db))) in \(sql.prefix(80))") }
        return rc == SQLITE_DONE
    }

    var lastID: Int64 { sqlite3_last_insert_rowid(db) }

    func meta(_ k: String) -> Data? {
        var out: Data?
        run("SELECT v FROM meta WHERE k=?", [k]) { st in
            if let p = sqlite3_column_blob(st, 0) { out = Data(bytes: p, count: Int(sqlite3_column_bytes(st, 0))) }
        }
        return out
    }

    func setMeta(_ k: String, _ v: Data?) {
        if let v { run("INSERT OR REPLACE INTO meta(k,v) VALUES(?,?)", [k, v]) } else { run("DELETE FROM meta WHERE k=?", [k]) }
    }

    // after writing rows the bar loads: it reloads only when "generation" changed (AppDelegate.reloadIndex)
    func bumpGeneration() { setMeta("generation", string: UUID().uuidString) }

    func metaString(_ k: String) -> String? { meta(k).flatMap { String(data: $0, encoding: .utf8) } }
    func setMeta(_ k: String, string: String?) { setMeta(k, string?.data(using: .utf8)) }

    struct ContentMatch {
        let id: Int64
        let path: String
        let src: Int
        let loc: Float
        let row: Int64          // content rowid, for its excerpt
        let expression: String  // the MATCH it came from
        let strength: Float
    }

    func addContent(_ id: Int64, _ text: String, src: Src = .text, loc: Double = 0) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        run("INSERT INTO content(file_id,body,src,loc) VALUES(?,?,?,?)", [id, text, src.rawValue, loc])
    }

    // Best passage per match first. Excerpts are left to `excerpt`: highlighting every candidate costs
    // far more than finding them, and only the few shown need one. `stale` abandons the query part-way.
    func contentMatches(_ query: String, literal: Bool = false, stale: (() -> Bool)? = nil,
                        include: ((Int64, String) -> Bool)? = nil) -> [ContentMatch] {
        let terms = Array(nameTokens(query).filter { literal || !stopwords.contains($0) }.prefix(24))
        guard !terms.isEmpty else { return [] }
        // Quotes bind words as data, so user input cannot inject FTS operators.
        // The last word may still be being typed: it also matches as a prefix ("invo" finds invoice).
        let expression = literal ? "\"" + terms.joined(separator: " ") + "\"" : terms.enumerated().map { i, t in
            "\"" + t + "\"" + (i == terms.count - 1 && t.count >= 3 ? "*" : "")
        }.joined(separator: " AND ")
        var result: [ContentMatch] = [], seen = Set<Int64>()
        // Stream rowids in BM25 order. OFFSET prevents flattening so metadata
        // lookups stop after the first 300 distinct eligible files.
        _ = interruptible(when: stale) {
            scan("""
                SELECT c.c0, c.c2, c.c3, m.id, f.path, m.score FROM
                    (SELECT rowid AS id, bm25(content) AS score FROM content WHERE content MATCH ?
                     ORDER BY score LIMIT -1 OFFSET 0) m
                CROSS JOIN content_content c ON c.id=m.id CROSS JOIN files f ON f.id=c.c0
                """, [expression], until: { result.count == 300 }) { st in
                let id = sqlite3_column_int64(st, 0)
                guard seen.insert(id).inserted else { return }
                let path = colText(st, 4)
                guard include?(id, path) != false else { return }
                result.append(ContentMatch(id: id, path: path, src: Int(sqlite3_column_int(st, 1)),
                                           loc: Float(sqlite3_column_double(st, 2)), row: sqlite3_column_int64(st, 3), expression: expression,
                                           strength: -Float(sqlite3_column_double(st, 5))))
            }
        }
        return stale?() == true ? [] : result
    }

    // Statements started inside `body` stop early (SQLITE_INTERRUPT) once `stale` returns true, so a search
    // the user has typed past stops reading instead of holding up the next one. Scopes nest.
    private final class Interrupt { var stale: (() -> Bool)? }
    private let interrupt = Interrupt()

    func interruptible<T>(when stale: (() -> Bool)?, _ body: () -> T) -> T {
        guard let stale else { return body() }
        let outer = interrupt.stale
        interrupt.stale = stale
        if outer == nil {
            sqlite3_progress_handler(db, 1000, { ctx in
                guard let ctx else { return 0 }
                return Unmanaged<Interrupt>.fromOpaque(ctx).takeUnretainedValue().stale?() == true ? 1 : 0
            }, Unmanaged.passUnretained(interrupt).toOpaque())
        }
        defer {
            interrupt.stale = outer
            if outer == nil { sqlite3_progress_handler(db, 0, nil, nil) }
        }
        return body()
    }

    func excerpt(_ m: ContentMatch) -> String {
        var out = ""
        run("SELECT snippet(content,1,'«','»','…',16) FROM content WHERE content MATCH ? AND rowid=?", [m.expression, m.row]) { out = colText($0, 0) }
        return out
    }

    // FTS5 can only find file_id by reading every row through the full-text table; its content shadow table
    // (c0 = file_id) yields the same rowids several times faster, and rowid deletes are direct
    func deleteContent(_ id: Int64) {
        run("DELETE FROM content WHERE rowid IN (SELECT id FROM content_content WHERE c0=?)", [id])
    }

    func deleteFile(_ id: Int64) {
        deleteContent(id)
        run("DELETE FROM vecs WHERE file_id=?", [id])
        run("DELETE FROM files WHERE id=?", [id])
    }
}

func colText(_ st: OpaquePointer, _ i: Int32) -> String {
    sqlite3_column_text(st, i).map { String(cString: $0) } ?? ""
}
