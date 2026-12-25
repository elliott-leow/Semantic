import Foundation
import SQLite3

enum DiscoveryChecks {
    static func run(root: URL) -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func check(_ name: String, _ ok: Bool) { out.append((name, ok)) }
        let fm = FileManager.default
        let dir = root.appendingPathComponent("Discovery")
        try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("source.sqlite").path
        do {
            let writer = Store(path: file)!
            writer.run("INSERT INTO files(path, name, kind) VALUES('/tmp/test', 'test', 5)")
        }
        // A closed, checkpointed WAL DB can be copied without its sidecars.
        let copy = file + ".copy"
        try! fm.copyItem(atPath: file, toPath: copy)
        let reader = Store(readonly: true, path: copy)!
        var queryOnly = false
        reader.run("PRAGMA query_only") { queryOnly = sqlite3_column_int($0, 0) == 1 }
        check("cold read-only launch can open a checkpointed index without WAL sidecars",
              queryOnly && Index.load(store: reader).byPath["/tmp/test"] != nil)

        let db = Store(path: ":memory:")!
        @discardableResult func add(_ path: String, _ kind: Kind = .doc) -> Int64 {
            db.run("INSERT INTO files(path,name,kind,mtime,size,snippet) VALUES(?,?,?,100,123,'')",
                   [path, (path as NSString).lastPathComponent, kind.rawValue])
            return db.lastID
        }
        let camel = add("/Demo/ProjectFinalReport.pdf")
        add("/Demo/Final Report.pdf")
        let clip = add("clip:private", .clip)
        let spaced = add("/Demo/Project Filing Rules.pdf")
        add("/Demo/Appointment.txt")
        add("/Demo/Invoice5816123.pdf")
        let original = Index.load(store: db)
        let engine = Engine(index: original)
        engine.learning = false
        func find(_ q: String) -> [String] { engine.build("file: " + q).hits.map(\.title) }
        check("initials match camel case and spaced filenames", Set(find("pfr")) == ["ProjectFinalReport.pdf", "Project Filing Rules.pdf"])
        check("omitted vowels match across name tokens", find("fnl rprt").first == "Final Report.pdf")
        check("two partial words can be typed together", find("finrep").first == "Final Report.pdf")
        check("two typos in a long word find the intended file", find("apponitmant").first == "Appointment.txt")
        check("two incorrect digits do not fuzzy-match identifiers", find("invoice5817124").isEmpty)
        check("approximate initials cannot resolve a file command", engine.bestFile("pfr", strong: true) == nil)

        let cache = NameCache(url: dir.appendingPathComponent("private.cache"))
        let stamp = db.meta("fileStamp")!
        cache.write(original.entries, ids: original.byID, stamp: stamp)
        db.run("UPDATE files SET name='Fresh clipboard',snippet='Private text' WHERE id=?", [clip])
        db.run("INSERT INTO vecs(file_id,src,v) VALUES(?,?,?)", [spaced, Src.text.rawValue, Data(repeating: 1, count: DIM)])
        let hot = Index.load(store: db, cache: cache)
        check("cache contains only files and re-reads private rows", cache.read(stamp)?.ids.count == original.entries.count - 1 &&
              hot.entries[hot.byID[clip]!].snippet == "Private text" && db.meta("fileStamp") == stamp)
        check("cached and fresh rows retain vector order", hot.byID == original.byID && hot.rows(of: hot.byID[spaced]!) == [0] && hot.names == original.names)
        check("cache is owner-only", (try? fm.attributesOfItem(atPath: cache.url.path)[.posixPermissions] as? Int) == 0o600)
        db.run("UPDATE files SET name='Updated.pdf',path='/Demo/Updated.pdf' WHERE id=?", [camel])
        check("file changes invalidate persisted names even without a generation bump",
              stamp != db.meta("fileStamp") && Index.load(store: db, cache: cache).byPath["/Demo/Updated.pdf"] != nil)
        let latest = db.meta("fileStamp")!
        cache.write(hot.entries, ids: hot.byID, stamp: latest)
        var bytes = try! Data(contentsOf: cache.url)
        bytes[bytes.count / 2] ^= 1
        try! bytes.write(to: cache.url)
        check("a corrupt cache falls back to live SQLite rows", cache.read(latest) == nil &&
              Index.load(store: db, cache: cache).byPath["/Demo/Updated.pdf"] != nil)

        let before = dir.path + "/old.txt", after = dir.path + "/new.txt"
        add(before)
        let prior = Index.load(store: db)
        let hidden = dir.path + "/ignored.txt", secret = dir.path + "/secret.xyz"
        for path in [after, hidden, secret] { fm.createFile(atPath: path, contents: Data("example".utf8)) }
        try! "ignored.txt".write(to: dir.appendingPathComponent(".semanticignore"), atomically: true, encoding: .utf8)
        let live = LiveFiles(paths: [before, after, hidden, secret], roots: [dir.path], rules: IndexRules(["*.xyz"]))
        let now = Index.load(store: db, previous: prior, live: live)
        check("a rename is searchable before the next commit", now.byPath[before] == nil && now.byPath[after] != nil &&
              Engine(index: now).build("new.txt").hits.first?.path == after)
        check("temporary names respect config and inherited ignore rules", now.byPath[secret] == nil && now.byPath[hidden] == nil)
        var parents: [String: Indexer.Start] = [:]
        check("Spotlight cannot bring back excluded names", !live.permits(secret, parents: &parents) &&
              !live.permits(hidden, parents: &parents) && live.permits(after, parents: &parents))
        let newID = add(after)
        let committed = Index.load(store: db, previous: now, live: live)
        check("committed rows replace provisional names once", committed.entries.filter { $0.path == after }.count == 1 &&
              committed.byID[newID] == committed.byPath[after])
        let habits = Habits(path: file)
        habits.setContext("/Demo/Editor.app")
        habits.recordPick("new", after)
        _ = habits.prior()
        let nearby = habits.fileContext(in: committed)
        let picked = committed.entries[committed.byID[newID]!]
        let other = committed.entries[committed.byPath["/Demo/Appointment.txt"]!]
        check("recent folder and front app break ties locally", nearby.boost(picked) > nearby.boost(other) && nearby.boost(other) > 0)
        fm.createFile(atPath: dir.path + "/.git", contents: Data())
        let focused = FileContext(folder: dir.path + "/Sources")
        check("nearby project wins over an unrelated file", focused.boost(picked) > focused.boost(other))

        add("/Applications/Aurora.app", .app)
        for i in 1...8 {
            let doc = add("/Work/Aurora-\(i).pdf")
            db.addContent(doc, "Aurora")
            db.run("UPDATE files SET mtime=? WHERE id=?", [Date().timeIntervalSince1970, doc])
        }
        let launcher = Engine(index: Index.load(store: db))
        launcher.learning = false
        check("app prefixes remain ahead of recent filename and body matches",
              launcher.build("auror").hits.first?.path == "/Applications/Aurora.app")

        for i in 1...350 { db.addContent(camel, "raven", src: .page, loc: Double(i)) }
        let within = add("/Work/short.pdf")
        db.addContent(within, "A much longer passage containing raven in context", src: .page, loc: 85)
        check("long documents occupy only one candidate slot", db.contentMatches("raven").map(\.id) == [camel, within])
        check("a better passage can break a tie between filenames", Engine(index: Index.load(store: db)).build("grep:raven").hits.first?.path == "/Demo/Updated.pdf")
        for i in 0..<310 { db.addContent(add("/Demo/out-\(i).pdf"), "raven", src: .page, loc: 1) }
        let hit = Engine(index: Index.load(store: db)).build("in:/Work grep:raven").hits.first
        check("out-of-scope matches do not exhaust the content limit", hit?.path == "/Work/short.pdf" && hit?.subtitle.contains("Page 85") == true)
        return out
    }
}
