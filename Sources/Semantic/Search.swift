import Accelerate
import AppKit
import Foundation
import SQLite3

// Keep input order for the vector mapping and tie breaks. Each chunk owns a disjoint
// range of output slots, and concurrentPerform joins before the array is published.
private func parallelMap<T, U>(_ items: [T], _ transform: (T) -> U) -> [U] {
    guard items.count >= 8192 else { return items.map(transform) }
    return items.withUnsafeBufferPointer { src in
        [U](unsafeUninitializedCapacity: src.count) { buf, filled in
            let base = buf.baseAddress!, chunks = 32
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                for i in src.count * c / chunks..<src.count * (c + 1) / chunks { (base + i).initialize(to: transform(src[i])) }
            }
            filled = src.count
        }
    }
}

// Constants only; a class so hot loops read fields in place instead of copying a dozen references.
final class Entry {
    let path: String      // file path, or URL / opaque key for non-file kinds
    let name: String
    let lname: String
    let stem: String      // lname without its extension
    let words: [String]   // stem tokens other than stopwords
    let stemCount: Int    // all stem tokens
    let ascii: Bool       // lname is ASCII, so substring tests can compare bytes
    let pathTokens: [String]
    let asciiPath: Bool   // the whole path is ASCII
    let lpath: String
    let tokens: [String]
    let initials: String
    let kind: Kind
    let mtime: Double
    let size: Int
    let ext: String
    let snippet: String   // kept only for kinds that are shown or acted on by their text
    let dupKey: String    // equal for copies of the same file

    struct Row {
        let path: String, name: String, kind: Kind, mtime: Double, size: Int, snippet: String
        let parent: String, folder: [String], reused: Entry?
    }

    init(_ row: Row) {
        (path, name, kind, mtime, size, snippet) = (row.path, row.name, row.kind, row.mtime, row.size, row.snippet)
        pathTokens = row.folder
        lpath = path.lowercased()
        asciiPath = path.utf8.allSatisfy { $0 < 128 }
        lname = name.lowercased()
        ascii = lname.utf8.allSatisfy { $0 < 128 }
        // Preserve NSString's rules for unusual extensions, including names with spaces.
        let dotted = name.utf8.contains(46)
        ext = kind.isFile && dotted ? (name as NSString).pathExtension.lowercased() : ""
        var base = dotted ? (lname as NSString).deletingPathExtension : lname
        base.makeContiguousUTF8()
        stem = base
        tokens = nameTokens(name)
        let parts = stemTokens(lname: lname, stem: stem, nameTokens: tokens, ascii: ascii)
        stemCount = parts.count
        words = parts.filter { !stopwords.contains($0) }
        if kind == .app { initials = String(tokens.compactMap(\.first)) }
        else if kind.isFile && ascii {
            var caps = [UInt8](), prev: UInt8 = 0
            for c in name.utf8.prefix(base.utf8.count) {
                if (c | 32) &- 97 < 26, (prev | 32) &- 97 >= 26 || (prev >= 97 && c < 97) { caps.append(c | 32) }
                prev = c
            }
            initials = String(decoding: caps, as: UTF8.self)
        } else { initials = "" }
        if kind.isFile && kind != .folder && kind != .app && size > 0 {
            if base.utf8.contains(0x29) || Engine.bytesContain(base, "copy") {
                base = Rx.replace(base, "(\\s*\\(\\d+\\)|\\s+copy(\\s+\\d+)?)+$", "")
            }
            dupKey = "\(row.parent)/\(base).\(ext)#\(size)"
        } else { dupKey = path }
    }
}

// NSString.deletingLastPathComponent, as a native string. A plain absolute path (no repeated or trailing slash,
// which is every file row) is cut at its last slash without the bridge; anything else is left to NSString.
// A bridged result hashes and compares through Swift's slow Unicode path, which made it most of a reload.
func parentPath(_ p: String) -> String {
    var p = p
    let fast: String? = p.withUTF8 { b in
        let n = b.count, slash = UInt8(ascii: "/")
        guard n > 1, b[0] == slash, b[n - 1] != slash else { return nil }
        var last = 0
        for i in 1..<n where b[i] == slash {
            if b[i - 1] == slash { return nil }
            last = i
        }
        return last == 0 ? "/" : String(decoding: UnsafeBufferPointer(rebasing: b[..<last]), as: UTF8.self)
    }
    if let fast { return fast }
    var out = (p as NSString).deletingLastPathComponent
    out.makeContiguousUTF8()
    return out
}

// nameTokens(stem) from the name's own tokens. An ASCII name is the stem, a dot and an alphanumeric extension,
// which the tokenizer reads as the stem's tokens plus one; anything else is tokenized again.
func stemTokens(lname: String, stem: String, nameTokens toks: [String], ascii: Bool) -> [String] {
    guard ascii else { return nameTokens(stem) }
    let n = lname.utf8.count, k = stem.utf8.count
    if k == n { return toks }
    var l = lname
    let plain = l.withUTF8 { b in
        k + 1 < n && b[k] == UInt8(ascii: ".") && b[(k + 1)...].allSatisfy { $0 &- 97 < 26 || $0 &- 48 < 10 }
    }
    return plain && !toks.isEmpty ? Array(toks.dropLast()) : nameTokens(stem)
}

// Snapshot of the index: entries plus one int8 matrix of vectors. Only the engine queue appends rows.
final class Index {
    var entries: [Entry] = []
    private(set) var newestFiles: [Int] = []
    var rowEntry: [Int32] = []
    var rowSrc: [UInt8] = []
    var rowLoc: [Float] = []
    var rowNorm: [Float] = []
    var byPath: [String: Int] = [:]
    var folders = Set<String>()
    var names = Set<String>()   // file names and names without extension, lowercased
    var lpaths = Set<String>()  // lowercased file paths
    var dirs = Set<String>()    // lowercased folder names occurring in some file's path
    var byID: [Int64: Int] = [:]
    var contentStore: Store?
    // Shared by the two snapshots of this generation only. A previous query never retains old entries.
    fileprivate final class Scores {
        let lock = NSLock()
        var last: (query: Engine.LexQuery, values: [Float])?
    }
    fileprivate var scores = Scores()
    private(set) var vecs: UnsafeMutablePointer<Int8>?
    private var capacity = 0
    private var sortedRows = 0           // rows loaded in entry order, found by binary search
    private var addedRows: [Int: [Int]] = [:]
    var rows: Int { rowEntry.count }

    deinit { vecs?.deallocate() }

    static func load(store: Store? = Store(readonly: true), vectors: Bool = true, previous: Index? = nil, live: LiveFiles = LiveFiles(), cache: NameCache? = nil, metadataReady: ((Index) -> Void)? = nil) -> Index {
        let ix = Index()
        guard let store else { return ix }
        ix.contentStore = store
        // A read transaction keeps metadata and vector row mappings in the same snapshot.
        store.exec("BEGIN")
        defer { store.exec("COMMIT") }
        ix.loadMetadata(store, previous: previous, live: live, cache: cache)
        metadataReady?(ix)
        if vectors { ix.loadVectors(store) }
        return ix
    }

    func loadMetadata(_ store: Store, previous: Index? = nil, live: LiveFiles = LiveFiles(), cache: NameCache? = nil) {
        var changes = live.resolve(previous: previous)
        var foldersSeen: [String: (String, [String])] = [:], input: [Entry.Row] = []
        let stamp = cache != nil && live.paths.isEmpty ? store.meta("fileStamp") : nil
        let cached = previous == nil ? stamp.flatMap { cache?.read($0) } : nil
        let filter = cached == nil ? "" : " WHERE kind > \(Kind.folder.rawValue)"
        var ids: [Int64] = []
        input.reserveCapacity(previous?.entries.count ?? 0)
        let complete = store.scan("SELECT id,path,name,kind,mtime,size,CASE WHEN kind > ? THEN snippet ELSE '' END FROM files\(filter) ORDER BY id", [Kind.folder.rawValue], until: nil) { st in
            let id = sqlite3_column_int64(st, 0), path = colText(st, 1), name = colText(st, 2)
            let kind = Kind(rawValue: Int(sqlite3_column_int(st, 3))) ?? .other
            let mtime = sqlite3_column_double(st, 4), size = Int(sqlite3_column_int64(st, 5)), snippet = kind.isFile ? "" : colText(st, 6)
            if !live.paths.isEmpty && kind.isFile && !changes.keep(path) { return }
            ids.append(id)
            // A deleted id can be reused. Swift string equality alone misses changes in Unicode spelling.
            var reused: Entry?, parent = "", tokens: [String] = []
            if let previous, let i = previous.byID[id] {
                let e = previous.entries[i]
                if e.kind == kind, e.size == size, e.mtime == mtime, e.path.utf8.elementsEqual(path.utf8),
                   e.name.utf8.elementsEqual(name.utf8), e.snippet.utf8.elementsEqual(snippet.utf8) { reused = e }
            }
            if reused == nil {
                parent = parentPath(path)
                if let cached = foldersSeen[parent], cached.0.utf8.elementsEqual(parent.utf8) { tokens = cached.1 }
                else { tokens = nameTokens(parent); foldersSeen[parent] = (parent, tokens) }
            }
            input.append(Entry.Row(path: path, name: name, kind: kind, mtime: mtime, size: size, snippet: snippet,
                                   parent: parent, folder: tokens, reused: reused))
        }
        if let cached {
            // Merge the fresh non-file rows by id so vectors and tie breaks retain database order.
            var merged: [Entry.Row] = [], n = 0
            merged.reserveCapacity(cached.ids.count + ids.count)
            func append(_ id: Int64, _ row: Entry.Row) { byID[id] = merged.count; merged.append(row) }
            for (i, id) in cached.ids.enumerated() {
                while n < ids.count, ids[n] < id { append(ids[n], input[n]); n += 1 }
                append(id, cached.input[i])
            }
            while n < ids.count { append(ids[n], input[n]); n += 1 }
            input = merged
        } else {
            byID.reserveCapacity(ids.count)
            for (i, id) in ids.enumerated() { byID[id] = i }
            input.append(contentsOf: changes.added.values)
        }
        entries = parallelMap(input) { $0.reused ?? Entry($0) }
        if complete, let stamp, cached == nil { cache?.schedule(entries, ids: byID, stamp: stamp) }
        // Build independent lookup tables from the same immutable entries before either queue sees them.
        let rows = entries
        DispatchQueue.concurrentPerform(iterations: 4) { part in
            switch part {
            case 0:
                self.byPath.reserveCapacity(rows.count)
                for (i, e) in rows.enumerated() { self.byPath[e.path] = i }
                self.lpaths = Set(rows.lazy.filter { $0.kind.isFile }.map(\.lpath))
            case 1:
                self.names.reserveCapacity(rows.count)
                for e in rows where e.kind.isFile {
                    self.names.insert(e.lname)
                    if e.stem != e.lname { self.names.insert(e.stem) }
                    if e.kind == .folder { self.folders.insert(e.lname) }
                }
            case 2:
                var parents = Set<String>()
                for e in rows where e.kind.isFile {
                    let parent = parentPath(e.lpath)
                    if parents.insert(parent).inserted { self.dirs.formUnion(parent.split(separator: "/").map(String.init)) }
                }
            default:
                self.newestFiles = rows.indices.filter { rows[$0].kind.isFile }.sorted {
                    let a = rows[$0], b = rows[$1]
                    return a.mtime != b.mtime ? a.mtime > b.mtime : a.path < b.path
                }
            }
        }
    }

    func loadVectors(_ store: Store) {
        var n = 0
        store.run("SELECT count(*) FROM vecs") { n = Int(sqlite3_column_int64($0, 0)) }
        guard n > 0 else { return }
        let buf = UnsafeMutablePointer<Int8>.allocate(capacity: n * DIM)
        vecs?.deallocate()
        vecs = buf
        capacity = n
        rowEntry.reserveCapacity(n)
        rowSrc.reserveCapacity(n)
        rowLoc.reserveCapacity(n)
        store.run("SELECT file_id,src,v,loc FROM vecs ORDER BY file_id") { [self] st in
            let src = Int(sqlite3_column_int(st, 1))
            guard let i = byID[sqlite3_column_int64(st, 0)], (0..<SRC_COUNT).contains(src),
                  rows < n, sqlite3_column_bytes(st, 2) == DIM, let blob = sqlite3_column_blob(st, 2) else { return }
            memcpy(buf + rows * DIM, blob, DIM)
            rowEntry.append(Int32(i))
            rowSrc.append(UInt8(src))
            rowLoc.append(Float(sqlite3_column_double(st, 3)))
        }
        rowNorm = [Float](repeating: 0, count: rows)
        sb_norms_i8(buf, rows, &rowNorm)
        sortedRows = rows // both SELECTs are ordered by file id
    }

    // Value arrays are shared until mutated; never share a SQLite connection between queues.
    func metadataSnapshot(store: Store? = nil) -> Index {
        let ix = Index()
        ix.scores = scores
        ix.entries = entries
        ix.newestFiles = newestFiles
        ix.byPath = byPath
        ix.byID = byID
        ix.folders = folders
        ix.names = names
        ix.lpaths = lpaths
        ix.dirs = dirs
        ix.contentStore = store
        return ix
    }

    // a folder of this (lowercased) name is somewhere on an indexed file's path
    func hasFolder(_ name: String) -> Bool { folders.contains(name) || dirs.contains(name) }

    func rows(of e: Int) -> [Int] {
        var lo = 0, hi = sortedRows
        while lo < hi { let m = (lo + hi) / 2; if rowEntry[m] < Int32(e) { lo = m + 1 } else { hi = m } }
        var out: [Int] = []
        while lo < sortedRows, rowEntry[lo] == Int32(e) { out.append(lo); lo += 1 }
        return out + (addedRows[e] ?? [])
    }

    // Puts one new vector in place (replacing the entry's only row from that source). False when
    // the snapshot cannot express the change and must be reloaded instead.
    func append(entry e: Int, src: Int, vector v: Data) -> Bool {
        guard v.count == DIM, e < entries.count else { return false }
        let same = rows(of: e).filter { Int(rowSrc[$0]) == src }
        if same.count > 1 { return false }
        let r: Int
        if let old = same.first { r = old; rowLoc[r] = 0 } else {
            if rows == capacity {
                capacity = max(64, capacity * 2)
                let buf = UnsafeMutablePointer<Int8>.allocate(capacity: capacity * DIM)
                if let vecs { buf.update(from: vecs, count: rows * DIM); vecs.deallocate() }
                vecs = buf
            }
            r = rows
            rowEntry.append(Int32(e)); rowSrc.append(UInt8(src)); rowLoc.append(0); rowNorm.append(0)
            addedRows[e, default: []].append(r)
        }
        guard let vecs else { return false }
        _ = v.withUnsafeBytes { memcpy(vecs + r * DIM, $0.baseAddress!, DIM) }
        sb_norms_i8(vecs + r * DIM, 1, &rowNorm[r])
        return true
    }

    func vector(row r: Int) -> [Float] {
        guard let vecs else { return [] }
        return (0..<DIM).map { Float(vecs[r * DIM + $0]) / QSCALE }
    }
}

struct SearchResult {
    static let fileLimit = 5
    var hits: [Hit]
    var note: String
    var lookup: String?  // a plain name search that found few files: worth asking Spotlight

    init(hits: [Hit], note: String = "") {
        var files = 0
        var seen = Set<String>()
        self.hits = hits.filter { h in
            guard let path = h.path else { return true }
            guard seen.insert(path).inserted else { return false }
            files += 1
            return files <= Self.fileLimit
        }
        self.note = note
    }
}

final class Engine {
    static let shared = Engine()

    private let queue = DispatchQueue(label: "semantic.engine", qos: .userInteractive)
    private let quickQueue = DispatchQueue(label: "semantic.file-search", qos: .userInteractive)
    private let contentQueue = DispatchQueue(label: "semantic.content-search", qos: .userInitiated)
    private var quickIndex: Index
    private static let onQueue = DispatchSpecificKey<Bool>()
    private var index = Index()
    private var embedder: Embedder?
    private let warmQueue = DispatchQueue(label: "semantic.model-load", qos: .userInitiated)
    private var warming = false
    private var modelGeneration = 0
    private var intents: [Intent] = Actions.all + Commands.intents + [Assistant.intent]
    private var intentVecs: [Float] = []
    private var intentOf: [Int] = []
    private let lock = NSLock()
    private var generation = 0
    private var scratch = Scratch()
    private let spotQueue = DispatchQueue(label: "semantic.spotlight", qos: .userInitiated)
    var debug = false
    var learning = true   // off to measure ranking on its own (`--eval`)
    #if SEARCH_TESTS
    var spotlight = false
    #else
    var spotlight = true
    #endif

    // per-query buffers, reused on the engine queue
    private final class Scratch {
        var raw: [Float] = []
        var sem: [Float] = []
        var admitted: [Bool] = []
        var best: [Int32] = []
    }

    var onChange: (() -> Void)? // model became ready or the index was reloaded

    init(index: Index = Index(), embedder: Embedder? = nil, quickIndex: Index? = nil) {
        self.index = index
        self.quickIndex = quickIndex ?? index.metadataSnapshot()
        self.embedder = embedder
        queue.setSpecific(key: Self.onQueue, value: true)
    }

    // run on the engine queue, whether or not we are already on it
    func locked<T>(_ f: () -> T) -> T {
        DispatchQueue.getSpecific(key: Self.onQueue) == true ? f() : queue.sync(execute: f)
    }

    private let cache = NameCache(automatic: CommandLine.arguments.count == 1)
    private var live = LiveFiles()
    func setLiveFiles(_ files: LiveFiles) { lock.withLock { live = files } }

    private final class Load {
        let ready = DispatchSemaphore(value: 0)
        var index: Index?
        var store: Store?
    }

    // Metadata is read once, inside the transaction that then reads vectors: file search gets it as soon
    // as it is read, even while the model queue is busy.
    // The first load comes before any search queued after it: there is nothing to search without it. Later loads
    // are read on their own queue and swapped in when complete, so a search meanwhile uses the previous index
    // instead of waiting (the bar reloads as it opens, when files changed while it was hidden).
    func reloadIndex() {
        lock.lock()
        let first = !loaded, again = reloadQueued
        loaded = true
        if !first { reloadQueued = true }
        lock.unlock()
        if first { return loadInOrder() }
        if again { return }  // the reload still waiting to start reads the latest rows
        loadQueue.async {
            self.lock.lock()
            self.reloadQueued = false
            self.lock.unlock()
            guard let store = Store(readonly: true) else { return }
            let previous = self.quickQueue.sync { self.quickIndex }
            let ix = Index.load(store: store, previous: previous, live: self.lock.withLock { self.live }, cache: self.cache) { ix in
                let quick = ix.metadataSnapshot(store: Store(readonly: true))
                self.quickQueue.async {
                    self.quickIndex = quick
                    DispatchQueue.main.async { self.onChange?() }
                }
            }
            self.queue.async {
                self.index = ix
                DispatchQueue.main.async { self.onChange?() }
            }
        }
    }

    private let loadQueue = DispatchQueue(label: "semantic.index-load", qos: .userInitiated)
    private var loaded = false, reloadQueued = false  // under `lock`

    private func loadInOrder() {
        let job = Load()
        quickQueue.async {
            defer { job.ready.signal() }
            guard let store = Store(readonly: true) else { self.quickIndex = Index(); return }
            store.exec("BEGIN")
            let ix = Index()
            ix.loadMetadata(store, cache: self.cache)
            ix.contentStore = store
            (job.index, job.store) = (ix, store)
            self.quickIndex = ix.metadataSnapshot(store: Store(readonly: true))
            DispatchQueue.main.async { self.onChange?() }
        }
        queue.async {
            job.ready.wait()
            guard let ix = job.index, let store = job.store else { self.index = Index(); return }
            ix.loadVectors(store)
            store.exec("COMMIT")
            self.index = ix
            DispatchQueue.main.async { self.onChange?() }
        }
    }

    // on the engine queue: a full load now, shared with file search
    private func loadNow() {
        let ix = Index.load(previous: index, live: lock.withLock { live })
        index = ix
        let quick = ix.metadataSnapshot(store: Store(readonly: true))
        quickQueue.async { self.quickIndex = quick }
    }

    func warm(wait: Bool = false) {
        // The command-line verifier can wait; opening the bar must never wait for model loading.
        if wait {
            queue.sync {
                guard self.embedder == nil, let e = Embedder(multimodal: false, nCtx: 256) else { return }
                let prepared = Self.prepareIntents(e, self.intents)
                self.embedder = e
                (self.intentVecs, self.intentOf) = prepared
            }
            return
        }
        queue.async {
            if self.embedder != nil { self.embedPending(); return }
            guard !self.warming else { return }
            self.warming = true
            let generation = self.modelGeneration, intents = self.intents
            self.warmQueue.async {
                let e = Embedder(multimodal: false, nCtx: 256)
                let prepared = e.map { Self.prepareIntents($0, intents) }
                self.queue.async {
                    guard generation == self.modelGeneration else { return }
                    self.warming = false
                    self.embedder = e
                    if let prepared { (self.intentVecs, self.intentOf) = prepared }
                    DispatchQueue.main.async { self.onChange?() }
                    self.embedPending()
                }
            }
        }
    }

    func unload() {
        queue.async {
            self.modelGeneration += 1
            self.warming = false
            self.embedder = nil
        }
    }

    func sync(_ work: () -> Void) { queue.sync(execute: work) }

    private static func prepareIntents(_ e: Embedder, _ intents: [Intent]) -> ([Float], [Int]) {
        let all = intents.flatMap(\.exemplars)
        var h: UInt64 = 5381
        for b in (Indexer.modelTag + all.joined(separator: "|")).utf8 { h = h &* 33 &+ UInt64(b) }
        let key = "intents:\(h)"
        let store = Store()
        let intentOf = intents.enumerated().flatMap { i, it in Array(repeating: i, count: it.exemplars.count) }
        if let d = store?.meta(key), d.count == all.count * DIM * 4 {
            return (d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }, intentOf)
        }
        let intentVecs = all.flatMap { e.query($0) ?? [Float](repeating: 0, count: DIM) }
        store?.setMeta(key, intentVecs.withUnsafeBufferPointer { Data(buffer: $0) })
        return (intentVecs, intentOf)
    }

    // rows the bar itself added (clipboard history) get their vectors here, with the text model
    private func embedPending() {
        guard let e = embedder, let store = Store() else { return }
        var todo: [(Int64, String, String)] = []
        store.run("SELECT id, name, snippet FROM files WHERE state = 2 LIMIT 5") { todo.append((sqlite3_column_int64($0, 0), colText($0, 1), colText($0, 2))) }
        guard !todo.isEmpty else { return }
        // clips copied since the last load are not in the snapshot: load once, then add vectors in place
        if todo.contains(where: { index.byID[$0.0] == nil }) { loadNow() }
        var reload = false
        var completed = 0
        for (id, name, body) in todo {
            if let v = e.document(title: name, body: String(body.prefix(900))) {
                let q = quantize(v)
                store.exec("BEGIN")
                store.run("DELETE FROM vecs WHERE file_id=? AND src=?", [id, Src.text.rawValue])
                store.run("INSERT INTO vecs(file_id,src,v) VALUES(?,?,?)", [id, Src.text.rawValue, q])
                store.run("UPDATE files SET state = 1 WHERE id = ?", [id])
                store.exec("COMMIT")
                completed += 1
                if let i = index.byID[id], index.append(entry: i, src: Src.text.rawValue, vector: q) { continue }
                reload = true
            }
        }
        if reload { loadNow() }
        DispatchQueue.main.async { self.onChange?() }
        if todo.count == 5 && completed > 0 { queue.async { self.embedPending() } }
    }

    // MARK: learning from picks

    static func norm(_ q: String) -> String {
        Rx.replace(q.lowercased().trimmingCharacters(in: .whitespaces), "\\s+", " ")
    }

    // a chosen result, typed for or suggested; Habits keeps both the query and the routine
    func recordPick(_ query: String, _ key: String) {
        Habits.shared.recordPick(Self.norm(query), key)
    }

    private func boosts(_ q: String) -> [String: Float] { learning ? Habits.shared.boosts(q) : [:] }

    func indexed(_ key: String) -> Bool { locked { index.byPath[key] != nil } }

    // Those of `paths` without a row, in file search's copy of the index (current as soon as metadata is read,
    // without waiting for vectors). Blocks on that queue, so never call it from there.
    func unindexed(_ paths: [String]) -> [String] {
        quickQueue.sync { let ix = quickIndex; return paths.filter { ix.byPath[$0] == nil } }
    }

    // Before anything is typed: what habit says is wanted now (time of day, the app in front, recency).
    // Only things still present in the index are offered, so a deleted file or app quietly drops out.
    private func suggestions(_ ix: Index) -> SearchResult {
        var hits: [Hit] = []
        for (key, score) in Habits.shared.predictions(limit: 12) where hits.count < 6 {
            guard let i = ix.byPath[key] else { continue }
            let e = ix.entries[i]
            if e.kind.isFile, !FileManager.default.fileExists(atPath: e.path) { continue }
            var r = Ranked(i: i, score: score, lex: 0, loc: 0, src: 0)
            r.why.learned = score
            hits.append(hit(r, copies: 0, snapshot: ix))
        }
        return SearchResult(hits: hits, note: hits.isEmpty ? "" : "Suggested")
    }

    // MARK: lookups used by commands

    func findFolder(_ name: String) -> String? {
        locked {
            let n = name.lowercased()
            let c = index.entries.filter { $0.kind == .folder && $0.lname == n }.min { $0.path.count < $1.path.count }
            return (c ?? index.entries.filter { $0.kind == .folder && $0.lname.hasPrefix(n) }.min { $0.path.count < $1.path.count })?.path
        }
    }

    func findApp(_ name: String) -> String? {
        locked {
            let q = name.lowercased().trimmingCharacters(in: .whitespaces)
            let lq = LexQuery(q, nameTokens(q))
            return index.entries.filter { $0.kind == .app }.map { ($0, Self.lex(lq, $0)) }.filter { $0.1 >= 0.6 }.max { $0.1 < $1.1 }?.0.path
        }
    }

    // real files answering to a phrase like "the syllabus", best first; `strong` refuses a merely vague resemblance.
    // Documents are what people name this way, so they win ties against project files with a similar name.
    func bestFiles(_ phrase: String, strong: Bool = false, count: Int = 1) -> [String] {
        locked {
            let q = Rx.replace(phrase.lowercased(), "^(the|my|a|an|this|that) ", "")
            let ok: Set<Kind> = [.doc, .image, .audio, .video, .other]
            var r = rank(rest: q, filters: Filters(), gate: 3.4, boosts: [:], approximate: false).filter { ok.contains(index.entries[$0.i].kind) }.prefix(25).map { x -> Ranked in
                var x = x
                let k = index.entries[x.i].kind
                x.score += k == .doc ? 0.8 : (k == .other ? -0.6 : 0)
                return x
            }
            r.sort { $0.score > $1.score }
            guard let top = r.first, !strong || top.lex >= 0.4 || top.score >= 5.4 else { return [] }
            var seen = Set<String>()
            return r.filter { seen.insert(index.entries[$0.i].dupKey).inserted }.prefix(count).map { index.entries[$0.i].path }
        }
    }

    func bestFile(_ phrase: String, strong: Bool = false) -> String? { bestFiles(phrase, strong: strong).first }

    func newestIndexed(kinds: Set<Kind>?, exts: Set<String>?, count: Int) -> [(String, Double)] {
        locked {
            index.entries.filter { e in
                guard e.kind.isFile, e.kind != .folder, e.kind != .app else { return false }
                if let exts { return exts.contains(e.ext) }
                if let kinds { return kinds.contains(e.kind) }
                return true
            }.sorted { $0.mtime > $1.mtime }.prefix(count).map { ($0.path, $0.mtime) }
        }
    }

    // MARK: search

    func search(_ text: String, chips: [String] = [], done: @escaping (SearchResult) -> Void) {
        lock.lock()
        generation += 1
        let gen = generation
        lock.unlock()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        quickQueue.async {
            guard self.isCurrent(gen) else { return }
            let begun = Date()
            if chips.isEmpty, text.isEmpty {
                self.deliver(self.suggestions(self.quickIndex), generation: gen, stage: .full, done: done)
                return
            }
            // both passes share one reading of the text as arithmetic
            let calc = chips.isEmpty ? Calc.answer(text) : nil
            let stale = { !self.isCurrent(gen) }
            let plan = chips.isEmpty ? self.filePlan(FileQuery(text, isCalc: calc != nil), in: self.quickIndex, quick: true, calc: calc) : nil
            // Names first: they are in memory, and they are what a launcher is typed for ("fin" is Finder).
            // When content has to be read too, the names wait for it until `contentBudget` after the search began,
            // so a quick content pass replaces them before anything is drawn and a slow one ("fin*" on a cold disk)
            // never holds them up.
            var names: SearchResult?
            if let plan, !plan.query.contentOnly || !plan.readsContent,
               let r = self.fileResult(plan, quick: true, content: false, stale: stale) {
                names = r
                let wait = plan.readsContent ? max(0, Self.contentBudget - Date().timeIntervalSince(begun)) : 0
                self.deliver(r, generation: gen, stage: plan.readsContent ? .names : .content, after: wait, done: done)
            }
            // The full pass starts now, alongside the content pass. Stages are shown in order whichever finishes first.
            self.queue.async {
                guard self.isCurrent(gen) else { return }
                let r = self.build(text, chips: chips, calc: .some(calc), stale: stale)
                guard self.isCurrent(gen) else { return }
                self.deliver(r, generation: gen, stage: .full, done: done)
                if self.spotlight, let lookup = r.lookup { self.addSpotlight(lookup, to: r, generation: gen, done: done) }
            }
            guard let plan, plan.readsContent else { return }
            // I/O and SQLite lock waits cannot be interrupted until SQLite regains
            // control. Never put the next keystroke's name search behind them.
            self.contentQueue.async { [names] in
                guard self.isCurrent(gen) else { return }
                let read = { self.fileResult(plan, quick: true, stale: stale) }
                let content = plan.ix.contentStore.map { $0.interruptible(when: stale, read) } ?? read()
                guard self.isCurrent(gen) else { return }
                let unchanged = names.flatMap { n in content.map { Self.sameRows(n, $0) } } ?? false
                self.deliver(content, generation: gen, stage: .content, unchangedFrom: unchanged ? .names : nil, done: done)
            }
        }
    }

    // How long after a search begins its name matches wait for the content pass before they are shown on their
    // own: under a frame.
    static let contentBudget = 0.016

    // How far a search has got. A stage is shown only while its search is current and nothing from a later stage
    // of it has been shown, so a preliminary result can never replace a fuller one, whichever queue finishes first.
    private enum Stage: Int { case names = 1, content, full, spotlight }
    private var shown = (generation: 0, stage: 0)  // main queue only

    // A nil result, or one with the same rows as the stage on screen (`unchangedFrom`), only records the stage.
    private func deliver(_ result: SearchResult?, generation: Int, stage: Stage, after delay: Double = 0,
                         unchangedFrom earlier: Stage? = nil, done: @escaping (SearchResult) -> Void) {
        let show = {
            guard self.isCurrent(generation), self.shown.generation != generation || self.shown.stage < stage.rawValue else { return }
            let repeated = earlier.map { self.shown.generation == generation && self.shown.stage == $0.rawValue } ?? false
            self.shown = (generation, stage.rawValue)
            if let result, !repeated { done(result) }
        }
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: show) }
        else { DispatchQueue.main.async(execute: show) }
    }

    // whether two results draw the same rows
    private static func sameRows(_ a: SearchResult, _ b: SearchResult) -> Bool {
        a.note == b.note && a.hits.count == b.hits.count && zip(a.hits, b.hits).allSatisfy {
            $0.selectionIdentity == $1.selectionIdentity && $0.title == $1.title && $0.subtitle == $1.subtitle
                && $0.excerpt == $1.excerpt && $0.tag == $1.tag
        }
    }

    // Fill name-search gaps, including a new file inside a watched root whose scan is still queued.
    private func addSpotlight(_ text: String, to r: SearchResult, generation gen: Int, done: @escaping (SearchResult) -> Void) {
        let ix = index, have = Set(r.hits.compactMap(\.path))
        let scope = lock.withLock { live }
        let room = SearchResult.fileLimit - have.count
        guard room > 0 else { return }
        spotQueue.async {
            guard self.isCurrent(gen) else { return }
            var parents: [String: Indexer.Start] = [:]
            let paths = Spotlight.names(text, limit: room) { p in
                have.contains(p) || ix.byPath[p] != nil || !scope.permits(p, parents: &parents)
            }
            guard !paths.isEmpty else { return }
            self.queue.async {
                guard self.isCurrent(gen) else { return }
                var hits = r.hits
                let at = (hits.lastIndex { $0.path != nil }).map { $0 + 1 } ?? 0
                hits.insert(contentsOf: paths.map { p -> Hit in
                    var h = self.pathHit(p)
                    h.why = "Spotlight name match"
                    return h
                }, at: at)
                self.deliver(SearchResult(hits: hits, note: r.note), generation: gen, stage: .spotlight, done: done)
            }
        }
    }

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation
    }

    private func deliver(_ result: SearchResult, generation: Int, done: @escaping (SearchResult) -> Void) {
        DispatchQueue.main.async {
            if self.isCurrent(generation) { done(result) }
        }
    }

    // Preliminary results are file lookups only. Resolver and local-action interpretation
    // stay on the model queue, so an uncertain command is never provisionally executable.
    private static func hasLiteralName(_ text: String, in index: Index) -> Bool {
        index.names.contains(text.lowercased()) || index.lpaths.contains((text as NSString).expandingTildeInPath.lowercased())
    }

    // File search's reading of the text, made once for its name pass and its content pass.
    private struct FilePlan {
        let ix: Index, query: FileQuery, filters: Filters, rest: String, literalName: Bool
        let lexes: [Float]?, boosts: [String: Float]
        // whether rank would read the full-text index: not for patterns, exact names, or a letter or two
        let readsContent: Bool
    }

    private func filePlan(_ query: FileQuery, in ix: Index, quick: Bool = false, calc: CalcResult? = nil) -> FilePlan? {
        let text = query.input
        if query.error != nil {
            return FilePlan(ix: ix, query: query, filters: Filters(), rest: "", literalName: false, lexes: nil, boosts: [:], readsContent: false)
        }
        let literalName = !query.explicit && Self.hasLiteralName(text, in: ix)
        if quick, !query.explicit, !literalName {
            guard calc == nil, !Assistant.looksLikeQuestion(text),
                  Calc.rx(text.lowercased(), "^(?:please )?(?:convert|turn|change|export|save|make|rename|move|copy|zip|compress|resize|rotate|trash|delete|print|email|send|mail|remind|set|create|run|quit|close)\\b.*") == nil else { return nil }
        }
        let filters: Filters, rest: String
        if query.explicit { (filters, rest) = (query.filters, query.text.lowercased()) }
        else if literalName { (filters, rest) = (Filters(), text.lowercased()) }
        else {
            (filters, rest) = Filters.parse(text, folderExists: ix.hasFolder)
        }
        let ranking = LexQuery.ranking(rest)
        // every entry's name match is needed then; both passes and the full pass reuse them
        let broad = filters.isEmpty || (filters.kinds?.count ?? 0) > 1
        let lexes = query.pattern == nil && broad && !rest.isEmpty && !query.contentOnly ? Self.lexes(ranking, ix) : nil
        let reads = query.pattern == nil && !literalName && (query.contentOnly || ranking.len >= 3)
        return FilePlan(ix: ix, query: query, filters: filters, rest: rest, literalName: literalName, lexes: lexes,
                         boosts: boosts(Self.norm(query.explicit ? query.text : text)), readsContent: reads)
    }

    // The quick pass, final file results and Show More all use the same order and duplicate keys.
    private func fileHits(_ plan: FilePlan, quick: Bool = false, content: Bool = true, skip: Int = 0,
                          limit: Int = SearchResult.fileLimit, stale: (() -> Bool)? = nil) -> [Hit] {
        let ix = plan.ix, query = plan.query
        guard query.error == nil, limit > 0 else { return [] }
        var seen = Set<String>(), hits: [Hit] = []
        func take(_ r: Ranked) {
            let e = ix.entries[r.i]
            if e.kind.isFile, seen.insert(e.dupKey).inserted, seen.count > skip {
                hits.append(hit(r, copies: 0, snapshot: ix))
            }
        }
        if query.pattern != nil || (plan.rest.isEmpty && !plan.filters.isEmpty) {
            // File listing scores increase monotonically with mtime. Stop at the requested
            // page instead of materialising and sorting a Ranked for every matching file.
            for (n, i) in ix.newestFiles.enumerated() {
                if n % 256 == 0, stale?() == true { return [] }
                let e = ix.entries[i]
                if query.pattern != nil {
                    guard query.matches(e) else { continue }
                    take(Ranked(i: i, score: 1, lex: 1, loc: 0, src: 0))
                } else {
                    guard plan.filters.matches(e) else { continue }
                    take(Ranked(i: i, score: Float((e.mtime - 1.6e9) / 86400), lex: 0, loc: 0, src: 0, why: Why(newest: true)))
                }
                if hits.count == limit { break }
            }
        } else {
            let ranked = rank(rest: plan.rest, filters: plan.filters, gate: 3.4, boosts: plan.boosts, nameOnly: plan.literalName,
                              contentOnly: query.contentOnly, content: content, snapshot: ix, semantic: !quick, lexes: plan.lexes, stale: stale)
            for r in ranked {
                take(r)
                if hits.count == limit { break }
            }
        }
        return hits
    }

    private func fileResult(_ plan: FilePlan, quick: Bool = false, content: Bool = true, stale: (() -> Bool)?) -> SearchResult? {
        let query = plan.query, text = quick ? query.input : query.text
        if let error = query.error { return SearchResult(hits: [], note: error) }
        var hits = fileHits(plan, quick: quick, content: content, stale: stale)
        if quick && (hits.isEmpty || stale?() == true) { return nil }
        let files = Assistant.attachmentFiles(hits.compactMap(\.path))
        if !files.isEmpty, !Self.launching(text, hits) { hits.append(Assistant.hit(text, files: files)) }
        if quick, !query.explicit, text.count >= 2 { hits.append(Actions.web(text)) }
        let note = plan.filters.notes.joined(separator: " · ")
        return SearchResult(hits: hits, note: query.explicit || note.isEmpty ? note : "Filter: " + note)
    }

    // a single word whose best match is an app is someone opening that app, not a question about files
    private static func launching(_ text: String, _ hits: [Hit]) -> Bool {
        !text.contains(" ") && hits.first(where: { $0.path != nil })?.tag == Kind.app.label
    }

    // What lex needs from a query, worked out once rather than for every entry.
    struct LexQuery: Equatable {
        let q: String, qt: [String], qtLong: [Bool], expanded: String, suffix: String
        let slash: Bool, len: Int, ascii: Bool, qtAscii: Bool, prefixAscii: Bool, tokenPriority: Bool, tokenHasDigits: Bool

        init(_ q: String, _ qt: [String]) {
            self.q = q
            self.qt = qt
            // Numeric identifiers need exact digits, not typo correction; decide once per query.
            qtLong = qt.map { $0.count >= 4 && !$0.contains(where: { $0.isNumber }) }
            tokenHasDigits = qt.contains { $0.contains(where: { $0.isNumber }) }
            tokenPriority = qt.count == 1 || tokenHasDigits
            expanded = (q as NSString).expandingTildeInPath.lowercased()
            suffix = "/" + q
            slash = q.contains("/")
            len = q.count
            ascii = q.utf8.allSatisfy { $0 < 0x80 }
            qtAscii = qt.allSatisfy { $0.utf8.allSatisfy { $0 < 0x80 } }
            // a trailing CR could be half of a CR LF character, which bytes cannot tell
            prefixAscii = ascii && !q.utf8.contains(13)
        }

        // rank's reading: stopwords are dropped unless nothing else is left
        static func ranking(_ q: String) -> LexQuery {
            let all = nameTokens(q), qt = all.filter { !stopwords.contains($0) }
            return LexQuery(q, qt.isEmpty ? all : qt)
        }
    }

    static func lex(_ x: LexQuery, _ e: Entry) -> Float {
        let q = x.q, qt = x.qt
        if x.len == 0 { return 0 }
        if e.lname == q || e.stem == q { return 1 }
        if !qt.isEmpty, !x.slash {
            if e.words == qt { return 1 }
            if e.words.starts(with: qt) { return x.tokenPriority ? 0.95 : 0.9 }
        }
        if e.lpath == x.expanded || (x.slash && e.lpath.hasSuffix(x.suffix)) { return 1 }
        // "chrome" names Google Chrome as surely as a file named chrome.tsx
        if e.kind == .app, !qt.isEmpty, qt.allSatisfy({ e.tokens.contains($0) }) { return 0.95 }
        // ASCII on both sides (nearly always) compares bytes; otherwise characters
        let ascii = x.prefixAscii && e.ascii
        if ascii ? Self.bytesPrefix(e.lname, q) : e.lname.hasPrefix(q) { return 0.9 }
        var best: Float = 0
        if !qt.isEmpty {
            var names = 0, paths = 0, exactNames = 0, exactPaths = 0
            for t in qt {
                let name = tokenMatch(e.tokens, t, ascii: x.qtAscii && e.ascii, exact: x.tokenPriority)
                if name > 0 {
                    names += 1; paths += 1
                    if name == 2 { exactNames += 1; exactPaths += 1 }
                } else {
                    let path = tokenMatch(e.pathTokens, t, ascii: x.qtAscii && e.asciiPath, exact: x.tokenPriority)
                    if path > 0 { paths += 1 }
                    if path == 2 { exactPaths += 1 }
                }
            }
            if exactNames > 0 && exactPaths == qt.count { return 0.95 }
            if names == qt.count { return 0.8 }
            best = paths == qt.count ? 0.7 : 0.25 * Float(names) / Float(qt.count)
        }
        if x.len >= 3, x.ascii && e.ascii ? Self.bytesContain(e.lname, q) : e.lname.contains(q) { best = max(best, 0.65) }
        if x.slash, e.lpath.contains(x.expanded) { best = max(best, 0.7) }
        if e.kind == .app, x.len >= 2, ascii ? Self.bytesPrefix(e.initials, q) : e.initials.hasPrefix(q) { best = max(best, 0.7) }
        if best < 0.5, !qt.isEmpty, qt.count <= 4 {
            var all = true
            for (n, term) in qt.enumerated() where !e.tokens.contains(where: { token in
                (x.qtAscii && e.ascii ? Self.bytesPrefix(token, term) : token.hasPrefix(term)) || (x.qtLong[n] && Self.oneEdit(term, token, ascii: x.qtAscii && e.ascii) && !token.contains(where: { $0.isNumber }))
            }) { all = false; break }
            if all { best = (qt.count == e.tokens.count || qt.count == e.stemCount) ? 0.62 : 0.56 }
        }
        return best
    }

    // 0 absent, 1 prefix, 2 whole token. Descriptions need only the first prefix.
    @inline(__always)
    private static func tokenMatch(_ tokens: [String], _ term: String, ascii: Bool, exact: Bool) -> Int {
        var prefix = false
        for token in tokens where ascii ? bytesPrefix(token, term) : token.hasPrefix(term) {
            if !exact { return 1 }
            if ascii ? token.utf8.count == term.utf8.count : token == term { return 2 }
            prefix = true
        }
        return prefix ? 1 : 0
    }

    // for ASCII strings, the same answer as hasPrefix
    @inline(__always)
    static func bytesPrefix(_ s: String, _ t: String) -> Bool {
        var s = s, t = t
        return s.withUTF8 { a in t.withUTF8 { b in
            a.count >= b.count && (b.isEmpty || memcmp(a.baseAddress!, b.baseAddress!, b.count) == 0)
        } }
    }

    static func bytesContain(_ s: String, _ t: String) -> Bool {
        var s = s, t = t
        return s.withUTF8 { a in t.withUTF8 { b in
            b.isEmpty || (a.count >= b.count && memmem(a.baseAddress!, a.count, b.baseAddress!, b.count) != nil)
        } }
    }

    #if SEARCH_TESTS
    static func lexForChecks(_ q: String, _ qt: [String], _ e: Entry) -> Float { lex(LexQuery(q, qt), e) }
    #endif

    // One insertion, deletion, substitution or adjacent transposition; short words stay exact.
    static func oneEdit(_ a: String, _ b: String, ascii: Bool = false) -> Bool {
        let na = a.utf8.count, nb = b.utf8.count
        guard abs(na - nb) <= 4 else { return false }
        // ASCII (nearly every name) compares bytes in place; anything else compares characters
        if ascii || (a.utf8.allSatisfy({ $0 < 0x80 }) && b.utf8.allSatisfy({ $0 < 0x80 })) {
            guard abs(na - nb) <= 1 else { return false }
            var a = a, b = b
            return a.withUTF8 { x in b.withUTF8 { y in oneEdit(x, y) } }
        }
        let x = Array(a), y = Array(b)
        guard abs(x.count - y.count) <= 1 else { return false }
        return oneEdit(x, y)
    }

    static func oneEdit<C: RandomAccessCollection>(_ x: C, _ y: C) -> Bool where C.Element: Equatable, C.Index == Int {
        let nx = x.count, ny = y.count, n = min(nx, ny)
        var i = 0
        while i < n, x[x.startIndex + i] == y[y.startIndex + i] { i += 1 }
        if i == n { return true }
        func same(_ a: Int, _ b: Int) -> Bool {
            // x[a...] == y[b...]
            guard nx - a == ny - b else { return false }
            var a = a, b = b
            while a < nx { if x[x.startIndex + a] != y[y.startIndex + b] { return false }; a += 1; b += 1 }
            return true
        }
        if nx == ny {
            if same(i + 1, i + 1) { return true }
            return i + 1 < nx && x[x.startIndex + i] == y[y.startIndex + i + 1] && x[x.startIndex + i + 1] == y[y.startIndex + i] && same(i + 2, i + 2)
        }
        return nx > ny ? same(i + 1, i) : same(i, i + 1)
    }

    // how a score was made up, for the ⌥ breakdown
    struct Why {
        var name: Float = 0, meaning: Float = 0, words: Float = 0, app: Float = 0, kind: Float = 0
        var learned: Float = 0, recent: Float = 0, context: Float = 0, similarity: Float = 0
        var newest = false

        var text: String {
            if newest { return "newest first" }
            func f(_ v: Float) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
            return [("name", name), ("meaning", meaning), ("words", words), ("app", app), ("type", kind),
                    ("learned", learned), ("context", context), ("recent", recent)].filter { abs($0.1) >= 0.05 }.map { "\($0.0) \(f($0.1))" }
                .joined(separator: " · ") + (similarity > 0 ? String(format: "similarity %.2f", similarity) : "")
        }
    }

    struct Ranked {
        let i: Int
        var score: Float
        let lex: Float
        let loc: Float
        let src: Int
        var excerpt = ""
        var learned: Float = 0  // part of the score that came from picks and habit rather than the query
        var match: Store.ContentMatch?  // its excerpt is read only if the row is shown
        var why = Why()
    }

    struct SemanticSignal {
        let score: Float
        let admitted: Bool
    }

    private struct SourceStats {
        var mean = [Float](repeating: 0, count: SRC_COUNT), sd = [Float](repeating: 1, count: SRC_COUNT)
        var cnt = [Float](repeating: 0, count: SRC_COUNT)
    }

    private static func stats(_ raw: UnsafeBufferPointer<Float>, _ sources: [UInt8]) -> SourceStats {
        var sum = [Float](repeating: 0, count: SRC_COUNT), sq = sum, st = SourceStats()
        sources.withUnsafeBufferPointer { src in
            for r in 0..<raw.count {
                let s = Int(src[r]), v = raw[r]
                sum[s] += v; sq[s] += v * v; st.cnt[s] += 1
            }
        }
        for s in 0..<SRC_COUNT where st.cnt[s] > 1 {
            st.mean[s] = sum[s] / st.cnt[s]
            st.sd[s] = max(1e-3, (sq[s] / st.cnt[s] - st.mean[s] * st.mean[s]).squareRoot())
        }
        return st
    }

    @inline(__always)
    private static func signal(_ raw: Float, _ s: Int, _ st: SourceStats, gate: Float) -> SemanticSignal {
        if st.cnt[s] - 1 < gate * gate {
            // sb_scan_i8 returns the dot product against QSCALE-quantized
            // unit vectors, so division recovers approximate cosine.
            let cosine = raw / QSCALE
            let floor: Float = gate > 3.4 ? 0.78 : 0.70
            return SemanticSignal(score: 6 * max(0, min(1, cosine)), admitted: cosine >= floor)
        }
        let z = (raw - st.mean[s]) / st.sd[s]
        return SemanticSignal(score: z, admitted: z >= gate)
    }

    // A population z-score cannot exceed sqrt(n - 1). When that makes the
    // admission gate unreachable, require absolute similarity instead. The
    // conservative floors separate matching and unrelated synthetic text/image
    // fixtures with the shipped model; they are not a universal accuracy claim.
    static func semanticSignals(raw: [Float], sources: [UInt8], gate: Float) -> [SemanticSignal] {
        precondition(raw.count == sources.count)
        let st = raw.withUnsafeBufferPointer { stats($0, sources) }
        return raw.indices.map { signal(raw[$0], Int(sources[$0]), st, gate: gate) }
    }

    #if SEARCH_TESTS
    // Exercise the production admission, filename ordering and passage selection
    // without loading a model or relying on its floating-point output.
    func semanticRanksForChecks(_ query: String, vector: [Float], gate: Float = 3.4) -> [Ranked] {
        rank(rest: query, filters: Filters(), gate: gate, boosts: [:], queryVector: vector)
    }

    func rankForChecks(_ query: String, stale: (() -> Bool)? = nil) -> [Ranked] {
        rank(rest: query, filters: Filters(), gate: 3.4, boosts: [:], habits: [:], stale: stale)
    }
    #endif

    private static func lexes(_ x: LexQuery, _ ix: Index) -> [Float] {
        let cache = ix.scores
        if let last = cache.lock.withLock({ cache.last }), last.query == x { return last.values }
        let out = parallelMap(ix.entries) { filenameScore(x, $0) }
        cache.lock.withLock { cache.last = (x, out) }
        return out
    }

    // every entry worth showing for a query, best first; empty once `stale` says nobody is waiting for it.
    // `content: false` leaves out the full-text index (names and meaning only).
    private func rank(rest: String, filters: Filters, gate: Float, boosts: [String: Float], approximate: Bool = true, nameOnly: Bool = false, contentOnly: Bool = false,
                      content readContent: Bool = true, snapshot: Index? = nil, semantic: Bool = true, habits: [String: Float]? = nil,
                      queryVector: [Float]? = nil, lexes: [Float]? = nil, stale: (() -> Bool)? = nil) -> [Ranked] {
        if stale?() == true { return [] }
        let ix = snapshot ?? index
        let habit = habits ?? (learning ? Habits.shared.prior() : [:])
        let context = learning && approximate ? Habits.shared.fileContext(in: ix) : FileContext()
        // a file that was learned and then moved or renamed keeps what was learned under its name
        func moved(_ learned: [String: Float]) -> [String: Float] {
            var out: [String: Float] = [:]
            for (key, v) in learned where key.hasPrefix("/") && ix.byPath[key] == nil {
                out[(key as NSString).lastPathComponent.lowercased(), default: 0] += v
            }
            return out
        }
        // learned keys are few; look them up by entry instead of hashing every entry's path
        func byEntry(_ learned: [String: Float]) -> [Int: Float] {
            var out: [Int: Float] = [:]
            for (key, v) in learned { if let i = ix.byPath[key] { out[i] = v } }
            return out
        }
        let movedBoosts = moved(boosts), movedHabit = moved(habit), boostAt = byEntry(boosts), habitAt = byEntry(habit)
        let q = rest, listing = rest.isEmpty && !filters.isEmpty
        let lq = LexQuery.ranking(q)
        let identifier = lq.tokenHasDigits
        var content: [Int: Store.ContentMatch] = [:], strongest: Float = 0
        // a letter or two typed is the start of a name, not a word to look for inside files
        if readContent, !nameOnly, contentOnly || lq.len >= 3 {
            let matches = ix.contentStore?.contentMatches(q, literal: contentOnly, stale: stale) { id, path in
                guard let i = ix.byID[id], ix.entries[i].path == path else { return false }
                return filters.matches(ix.entries[i])
            }
            strongest = matches?.first?.strength ?? 0
            for match in matches ?? [] { if let i = ix.byID[match.id] { content[i] = match } }
            if stale?() == true { return [] }
        }

        // One embedding, one scan; source-normalized scores (or bounded absolute
        // scores for small populations) keep text, media and passages comparable.
        let qv = semantic && !nameOnly && !contentOnly && ix.rows > 0 && lq.len >= 3 ? (queryVector ?? embedder?.query(q)) : nil
        let n = ix.entries.count
        // buffers move out of the scratch and back, so reuse never copies them
        let reuse = DispatchQueue.getSpecific(key: Self.onQueue) == true
        var sem: [Float] = [], admitted: [Bool] = [], bestRow: [Int32] = []
        defer { if reuse && !sem.isEmpty { swap(&sem, &scratch.sem); swap(&admitted, &scratch.admitted); swap(&bestRow, &scratch.best) } }
        if let qv, let vecs = ix.vecs, ix.rows > 0 {
            if stale?() == true { return [] }
            var raw: [Float] = []
            if reuse { swap(&raw, &scratch.raw); swap(&sem, &scratch.sem); swap(&admitted, &scratch.admitted); swap(&bestRow, &scratch.best) }
            func reset<T>(_ a: inout [T], _ count: Int, _ v: T) {
                if a.count == count { for k in a.indices { a[k] = v } } else { a = [T](repeating: v, count: count) }
            }
            if raw.count != ix.rows { raw = [Float](repeating: 0, count: ix.rows) }
            reset(&sem, n, 0); reset(&admitted, n, false); reset(&bestRow, n, -1)
            raw.withUnsafeMutableBufferPointer { sb_scan_i8(qv, vecs, ix.rows, $0.baseAddress!) }
            raw.withUnsafeBufferPointer { raw in
                let st = Self.stats(raw, ix.rowSrc)
                for r in 0..<ix.rows {
                    let e = Int(ix.rowEntry[r]), signal = Self.signal(raw[r], Int(ix.rowSrc[r]), st, gate: gate)
                    // An admitted passage must remain the destination even if a
                    // different source has a higher score below its own gate.
                    if (signal.admitted && !admitted[e]) ||
                        (signal.admitted == admitted[e] && signal.score > sem[e]) {
                        sem[e] = signal.score; bestRow[e] = Int32(r)
                    }
                    if signal.admitted { admitted[e] = true }
                }
            }
            if reuse { swap(&raw, &scratch.raw) }
            if stale?() == true { return [] }
        }
        let scanned = !sem.isEmpty

        // a few typed letters say little semantically, so lean on the name match until the query grows
        let semWeight = min(1, Float(max(0, lq.len - 2)) / 4)
        let now = Date().timeIntervalSince1970
        var out: [Ranked] = []
        ix.entries.withUnsafeBufferPointer { es in
            for i in 0..<n {
                if i % 1024 == 0, stale?() == true { return }
                let e = es[i]
                let words = content[i]
                if contentOnly && words == nil { continue }
                if !filters.isEmpty {
                    guard filters.matches(e) else { continue }
                }
                let l = lexes?[i] ?? (approximate ? Self.filenameScore(lq, e) : Self.lex(lq, e))
                let boost = boostAt[i] ?? (movedBoosts.isEmpty ? 0 : movedBoosts[e.lname] ?? 0)
                var s: Float, learned: Float = 0, why = Why()
                if listing {
                    // newest first; for events, the ones closest to now
                    s = e.kind == .event ? -Float(abs(e.mtime - now) / 86400) : Float((e.mtime - 1.6e9) / 86400)
                    why.newest = true
                } else {
                    // Learned choices refine relevance; only a choice repeated for this exact query admits a result on its own.
                    guard l >= 0.5 || words != nil || (!nameOnly && !identifier && scanned && admitted[i]) || boost >= 7 else { continue }
                    if nameOnly, l < 0.9 { continue }
                    // Identifier tokens must also beat a prefix name that happens to contain the query.
                    let exactIdentifier = identifier && !contentOnly
                    why.name = l == 1 ? (exactIdentifier ? 26 : 16) : (l >= 0.95 ? (exactIdentifier ? 24 : 14) : (l >= 0.9 ? 10 : 6 * l + (l >= 0.56 && l < 0.65 ? 3 : 0)))
                    why.meaning = scanned ? (identifier ? 0.35 : semWeight) * min(6, sem[i]) : 0
                    if let words {
                        // Discount weaker passages only for content-led results. A filename
                        // prefix should keep its ordering when more passages are indexed.
                        why.words = identifier ? 10 : 5
                        if strongest > 0 && (contentOnly || l < 0.9) {
                            why.words -= 0.45 * (1 - words.strength / strongest)
                        }
                    }
                    s = why.name + why.meaning + why.words + min(9, boost)
                    // launching apps is what the bar is used for most: a named app outranks a file with a similar name,
                    // and a letter or two is almost always the start of an app's name
                    if e.kind == .app {
                        why.app = l >= 0.9 ? 7 : (l >= 0.7 ? 5 : (l > 0 ? 1 : 0))
                        if l >= 0.7 && lq.len <= 2 { why.app += 2 }
                        s += why.app
                    }
                    if e.kind == .other { s -= 0.4; why.kind -= 0.4 }
                    if e.kind == .web { s -= 1; why.kind -= 1 } // history is plentiful; let files win ties
                    if filters.softKinds.contains(e.kind) { s += 1.2; why.kind += 1.2 }
                    learned = min(9, boost)
                    if let h = habitAt[i] ?? (movedHabit.isEmpty ? nil : movedHabit[e.lname]) { s += min(4, h); learned += min(4, h) }
                    why.learned = learned
                    why.context = context.boost(e)
                    learned += why.context
                    s += why.context
                    if e.mtime > 0, e.kind.isFile {
                        let age = now - e.mtime
                        why.recent = age < 7 * 86400 ? 0.3 : (age < 30 * 86400 ? 0.15 : 0)
                        s += why.recent
                    }
                }
                let r = scanned ? Int(bestRow[i]) : -1
                // An exact passage is the most useful destination when exact words matched.
                out.append(Ranked(i: i, score: s, lex: l, loc: words?.loc ?? (r >= 0 ? ix.rowLoc[r] : 0),
                                  src: words?.src ?? (r >= 0 ? Int(ix.rowSrc[r]) : 0), learned: learned, match: words, why: why))
            }
        }
        if stale?() == true { return [] }
        let entries = ix.entries
        if !listing {
            // relevance decides what is worth showing; learning only orders it, so it never hides runners-up
            func relevance(_ r: Ranked) -> Float {
                // The identifier ordering bonus should not hide relevant runners-up.
                r.score - r.learned - (identifier && !contentOnly && r.lex >= 0.95 ? 10 : 0)
            }
            var topFile: Float = 0, topOther: Float = 0
            for r in out {
                if entries[r.i].kind.isFile { topFile = max(topFile, relevance(r)) }
                else { topOther = max(topOther, relevance(r)) }
            }
            out.removeAll { relevance($0) < (entries[$0.i].kind.isFile ? topFile : topOther) * 0.42 }
        }
        out.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            let a = entries[$0.i], b = entries[$1.i]
            if a.mtime != b.mtime { return a.mtime > b.mtime }
            return a.path < b.path
        }
        return out
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy"
        return f
    }()

    private static let dateLock = NSLock()

    private static func date(_ time: Double) -> String {
        dateLock.lock()
        defer { dateLock.unlock() }
        return dateFmt.string(from: Date(timeIntervalSince1970: time))
    }

    static func clock(_ t: Float) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }

    private func hit(_ r: Ranked, copies: Int, snapshot: Index? = nil) -> Hit {
        var h = makeHit(r, copies: copies, snapshot: snapshot)
        h.why = r.why.text
        let e = (snapshot ?? index).entries[r.i]
        if (e.kind.isFile && e.kind != .app || e.kind == .event) && e.mtime != 0 { h.date = e.mtime }
        return h
    }

    private func makeHit(_ r: Ranked, copies: Int, snapshot: Index?) -> Hit {
        var r = r
        if r.excerpt.isEmpty, let m = r.match { r.excerpt = (snapshot ?? index).contentStore?.excerpt(m) ?? "" }
        let e = (snapshot ?? index).entries[r.i]
        let path = e.path
        switch e.kind {
        case .web:
            let host = URL(string: path)?.host ?? path
            return Hit(title: e.name, subtitle: host, icon: .symbol("globe"), tag: "Web page", score: r.score, key: path) { _ in Sys.open(path) }
        case .clip:
            let text = e.snippet
            return Hit(title: e.name, subtitle: "Copied \(Self.date(e.mtime)) · ↩ copy again",
                       icon: .symbol("doc.on.clipboard"), tag: "Clipboard", score: r.score, key: path) { _ in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                Toast.show("Copied")
            }
        case .event:
            let when = Date(timeIntervalSince1970: e.mtime)
            return Hit(title: e.name, subtitle: Commands.whenFmt.string(from: when), icon: .symbol("calendar"), tag: "Event", score: r.score, key: path) { _ in
                Sys.script("tell application \"Calendar\"\nactivate\nview calendar at (current date) + \(Int(when.timeIntervalSinceNow))\nend tell")
            }
        case .contact:
            let id = String(path.dropFirst("contact:".count))
            let detail = e.snippet.replacingOccurrences(of: "contact. ", with: "")
            return Hit(title: e.name, subtitle: detail.isEmpty ? "Contact" : detail, icon: .symbol("person.crop.circle"), tag: "Contact", score: r.score, key: path) { _ in
                Sys.open("addressbook://" + Sys.enc(id))
            }
        case .note:
            let id = String(path.dropFirst("note:".count))
            return Hit(title: e.name, subtitle: String(e.snippet.prefix(90)), icon: .symbol("note.text"), tag: "Note", score: r.score, key: path) { _ in
                Sys.script("tell application \"Notes\"\nactivate\nshow note id \"\(id)\"\nend tell")
            }
        default: break
        }
        let dir = Paths.tilde(parentPath(path))
        var sub = e.kind == .app || e.mtime == 0 ? dir : "\(dir) · \(Self.date(e.mtime))"
        // the match was inside the file: say where, and open there
        let page = r.src == Src.page.rawValue && r.loc > 1 ? Int(r.loc) : 0
        let time = r.src == Src.media.rawValue && r.loc >= 5 && (e.kind == .audio || e.kind == .video) ? r.loc : 0
        if page > 0 { sub = "Page \(page) · " + sub }
        if time > 0 { sub = "At \(Self.clock(time)) · " + sub }
        if copies > 0 { sub += " · +\(copies) cop\(copies == 1 ? "y" : "ies")" }
        return Hit(title: e.name, subtitle: sub, icon: .file(path), tag: e.kind.label, score: r.score, key: path, path: path, excerpt: r.excerpt, previewPage: max(1, page)) { alt in
            let url = URL(fileURLWithPath: path)
            if alt { NSWorkspace.shared.activateFileViewerSelecting([url]); return }
            if page > 0, var c = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let browser = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) {
                // Preview cannot be told which page to show; a browser can
                c.fragment = "page=\(page)"
                if let u = c.url { NSWorkspace.shared.open([u], withApplicationAt: browser, configuration: NSWorkspace.OpenConfiguration()); return }
            }
            if time > 0 {
                Sys.script("""
                tell application "QuickTime Player"
                activate
                set d to open POSIX file \(Commands.quote(path))
                set current time of d to \(Int(time))
                play d
                end tell
                """)
                return
            }
            NSWorkspace.shared.open(url)
        }
    }

    private static let calcIcons = ["Calculator": "equal.square", "Convert": "arrow.left.arrow.right.square", "Date": "calendar", "Time": "clock"]

    private func opHit(_ op: Op, _ files: [String]) -> Hit {
        let names = files.count == 1 ? (files[0] as NSString).lastPathComponent : "\(files.count) files"
        return Hit(title: op.title, subtitle: op.unavailableReason ?? (op.detail.isEmpty ? names : op.detail), icon: .symbol(op.symbol), tag: op.unavailableReason == nil ? "Action" : "Unavailable", key: "op:" + op.id, unavailableReason: op.unavailableReason, stay: op.stay) { _ in
            guard op.unavailableReason == nil else { return }
            FileOps.run(op)
        }
    }

    // a file is in the bar: the text is a request about it
    // `question` is how the request reads when the file was named in the sentence rather than attached
    private func chipHits(_ text: String, _ files: [String], question: String? = nil) -> SearchResult {
        if text.isEmpty { return SearchResult(hits: FileOps.suggestions(files).map { opHit($0, files) }) }
        if Assistant.looksLikeQuestion(question ?? text) { return SearchResult(hits: Assistant.rows(question ?? text, files: files)) }
        if Calc.rx(text, "^(email|mail|send)\\b.*") != nil, Calc.rx(text.lowercased(), "^send (it |this )?to (my |the )?(desktop|documents|downloads)\\b.*") == nil {
            var h = Commands.email(text, nil, attached: files)
            if LLM.available {
                LLM.shared.preload()
                h.refine = { done in
                    LLM.shared.command(text, file: files.first) { j in
                        done((j?["action"] as? String) == "email" ? self.locked { Commands.email(text, j, attached: files) } : nil)
                    }
                }
            }
            return SearchResult(hits: [h])
        }
        let hits = FileOps.parse(text, files).map { opHit($0, files) }
        if !hits.isEmpty { return SearchResult(hits: hits) }
        // not something to do to the file, so it is something to ask about it
        let asks = Assistant.rows(question ?? text, files: files)
        let ask = asks[0]
        guard !Assistant.looksLikeQuestion(question ?? text), text.count >= 4, LLM.available else { return SearchResult(hits: asks) }
        LLM.shared.preload()
        var h = Hit(title: "Working out “\(text)”…", subtitle: (files[0] as NSString).lastPathComponent, icon: .symbol("sparkles"), tag: "Action", isPending: true, stay: true) { _ in }
        h.refine = { done in
            LLM.shared.command(text, file: files.first) { j in
                let op = j.flatMap { j in self.locked { FileOps.from(j, files) } }
                done(op.map { self.opHit($0, files) } ?? ask)
            }
        }
        return SearchResult(hits: [h])
    }

    private func pathHit(_ path: String) -> Hit {
        if let i = index.byPath[path] { return hit(Ranked(i: i, score: 0, lex: 0, loc: 0, src: 0), copies: 0) }
        // too new to be indexed yet
        let dir = Paths.tilde(parentPath(path))
        return Hit(title: (path as NSString).lastPathComponent, subtitle: "\(dir) · \(Resolver.age(path))", icon: .file(path),
                   tag: FileOps.kind(path).label, key: path, path: path) { alt in
            let url = URL(fileURLWithPath: path)
            if alt { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
        }
    }

    private func refHits(_ ref: Resolver.Ref, _ text: String) -> SearchResult {
        var hits: [Hit] = []
        if ref.capture { hits = [Assistant.screenHit(ref.question)] } else if let clip = ref.clipText {
            hits = [Assistant.clipHit(ref.question, clip)]
        } else {
            let cmd = ref.command.lowercased()
            let files = ref.files.map(pathHit)
            let justShow = cmd.isEmpty || Calc.rx(cmd, "^(open|show|show me|find|view|see|get|give me|where is|where are|list|reveal|what is|what are)$") != nil
            if justShow { hits = files + (ref.listing ? [] : chipHits("", ref.files).hits) } else {
                hits = chipHits(ref.command, ref.files, question: ref.question).hits + files
            }
            // other files the description could have meant: Tab on one to act on it instead
            hits += ref.alternates.map(pathHit)
            if justShow {
                let context = Assistant.attachmentFiles(Array((ref.files + ref.alternates).prefix(SearchResult.fileLimit)))
                if !context.isEmpty { hits.append(Assistant.hit(text, files: context)) }
            }
        }
        hits.append(Actions.web(text))
        return SearchResult(hits: hits, note: ref.label)
    }

    // `calc` is the text's calculator answer when the caller already has it; `stale` ends a superseded query early
    func build(_ text: String, chips: [String] = [], calc known: CalcResult?? = nil, stale: (() -> Bool)? = nil) -> SearchResult {
        if !chips.isEmpty { return chipHits(text, chips) }
        guard !text.isEmpty else { return SearchResult(hits: []) }
        let calc = known ?? Calc.answer(text)
        let fileQuery = FileQuery(text, isCalc: calc != nil)
        if fileQuery.explicit || Self.hasLiteralName(text, in: index), let plan = filePlan(fileQuery, in: index) {
            return fileResult(plan, stale: stale) ?? SearchResult(hits: [])
        }
        let ix = index
        let q = text.lowercased()

        var out: [Hit] = []
        if let c = calc {
            out.append(Hit(title: c.title, subtitle: c.detail + (c.copy.isEmpty ? "" : "  ·  ↩ copy"), icon: .symbol(Self.calcIcons[c.tag] ?? "equal.square"), tag: c.tag) { _ in
                guard !c.copy.isEmpty else { return }
                c.remember()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(c.copy, forType: .string)
                Toast.show("Copied \(c.title)")
            })
        }
        if !q.contains(" "), Rx.first(q, "^(https?://)?[a-z0-9-]+(\\.[a-z0-9-]+)*\\.[a-z]{2,}(/\\S*)?$") != nil {
            let u = q.hasPrefix("http") ? text : "https://" + text
            out.append(Hit(title: "Open \(text)", subtitle: Sys.browserName, icon: .symbol("globe"), tag: "URL") { _ in Sys.open(u) })
        }

        // the sentence names what it is about ("my most recent screenshot", "my screen", "my clipboard")
        if calc == nil, let ref = Resolver.extract(text) { return refHits(ref, text) }

        let (filters, rest) = calc == nil ? Filters.parse(text, folderExists: ix.hasFolder) : (Filters(), q)
        let learned = boosts(Self.norm(text))

        // intent pass: nearest exemplar per intent
        let iv = q.count >= 3 ? embedder?.query(q) : nil
        if stale?() == true { return SearchResult(hits: []) }
        var best = [Float](repeating: -1, count: intents.count)
        if let iv, !intentVecs.isEmpty, intentVecs.count == intentOf.count * DIM {
            var d = [Float](repeating: 0, count: intentOf.count)
            vDSP_mmul(intentVecs, 1, iv, 1, &d, 1, vDSP_Length(intentOf.count), 1, vDSP_Length(DIM))
            for x in 0..<intentOf.count { best[intentOf[x]] = max(best[intentOf[x]], d[x]) }
        }
        let fileSim = best.first ?? -1
        let rankedIntents = best.enumerated().dropFirst().sorted { $0.element > $1.element }
        if debug {
            print("  intents: file=\(String(format: "%.3f", fileSim)) " + rankedIntents.prefix(3).map { "\(intents[$0.offset].id)=\(String(format: "%.3f", $0.element))" }.joined(separator: " "))
            if !filters.isEmpty { print("  filters: \(filters.notes.joined(separator: ", "))  rest: “\(rest)”") }
        }

        // A typed app/file name always beats an inferred action. Only consulted for plain queries, whose
        // ranking reads the text the same way, so that pass's name matches are reused when they agree.
        let strongQuery = LexQuery(q, nameTokens(q)), rankQuery = LexQuery.ranking(rest)
        let lexes = filters.isEmpty && strongQuery == rankQuery ? Self.lexes(rankQuery, ix) : nil
        func strong(_ l: Float, _ e: Entry) -> Bool { l >= 0.9 || (l >= 0.7 && e.kind == .app) }
        lazy var strongName: Bool = lexes.map { l in ix.entries.indices.contains { strong(l[$0], ix.entries[$0]) } }
            ?? ix.entries.contains { strong(Self.lex(strongQuery, $0), $0) }
        var lead: [Hit] = [], trail: [Hit] = []
        var sawWeb = false
        for (n, r) in rankedIntents.prefix(3).enumerated() {
            let it = intents[r.offset]
            // an action the user chose for this exact query before is what they mean now
            let chosen = learned["intent:" + it.id] ?? 0
            guard r.element >= 0.78 || chosen >= 3 else { continue }
            let wins = chosen >= 3 || (n == 0 && r.element >= fileSim + 0.05 && calc == nil && filters.isEmpty && !strongName)
            guard wins || r.element >= fileSim - 0.05 else { continue }
            if it.id == "web" { sawWeb = true }
            let made = it.hits(text).map { h -> Hit in
                var h = h
                if h.key == nil { h.key = "intent:" + it.id }
                return h
            }
            if wins { lead += made } else { trail += made }
        }

        // a row the command model will refine: have the model and its prompt ready by the time it is asked
        if lead.contains(where: { $0.refine != nil }) || trail.contains(where: { $0.refine != nil }) { LLM.shared.preload() }

        // when an action or a computed answer already covers the query, only clearly related files are worth showing
        let gate: Float = lead.isEmpty ? 3.4 : 4.5
        if stale?() == true { return SearchResult(hits: []) }
        let ranked = rank(rest: rest, filters: filters, gate: gate, boosts: learned, nameOnly: calc != nil, lexes: lexes, stale: stale)
        if stale?() == true { return SearchResult(hits: []) }

        // copies of one file collapse into its best-ranked instance
        let limit = SearchResult.fileLimit
        var fileCount = 0, otherCount = 0
        var seen: [String: Int] = [:]
        var kept: [(Ranked, Int)] = []
        for r in ranked {
            let k = ix.entries[r.i].dupKey
            if let at = seen[k] { kept[at].1 += 1; continue }
            if ix.entries[r.i].kind.isFile {
                if fileCount >= limit { continue }
                fileCount += 1
            } else {
                if otherCount >= 3 { continue }
                otherCount += 1
            }
            seen[k] = kept.count
            kept.append((r, 0))
        }

        // Reuse only candidates that cleared the search relevance gate, never folders or apps.
        let contextFiles = Assistant.attachmentFiles(kept.compactMap { pair in
            let entry = ix.entries[pair.0.i]
            return entry.kind.isFile && entry.kind != .folder && entry.kind != .app ? entry.path : nil
        })
        lead = lead.map { Assistant.isAsk($0) ? Assistant.hit(text, files: contextFiles) : $0 }
        trail = trail.map { Assistant.isAsk($0) ? Assistant.hit(text, files: contextFiles) : $0 }
        let asksOutright = Calc.rx(q, "^(ask )?(chat ?gpt|gpt|claude|gemini)\\b.+") != nil
        if asksOutright || (calc == nil && filters.isEmpty && !strongName && Assistant.isComplex(q)), !lead.contains(where: Assistant.isAsk) {
            trail.removeAll(where: Assistant.isAsk)
            lead.insert(Assistant.hit(text, files: contextFiles), at: 0)
        }
        out += lead
        out += kept.filter { ix.entries[$0.0.i].kind.isFile }.map { hit($0.0, copies: $0.1) }
        out += kept.filter { !ix.entries[$0.0.i].kind.isFile }.map { hit($0.0, copies: $0.1) }
        out += trail
        // File searches expose their contextual Ask action without a separate attachment step.
        if !out.contains(where: Assistant.isAsk), (!contextFiles.isEmpty || q.split(separator: " ").count >= 3), calc == nil, !Self.launching(text, out) { out.append(Assistant.hit(text, files: contextFiles)) }
        if !sawWeb, q.count >= 2 { out.append(Actions.web(text)) }
        // Ask remains Ask. File operations are resolved before displaying an executable row.
        var result = SearchResult(hits: out, note: filters.notes.isEmpty ? "" : "Filter: " + filters.notes.joined(separator: " · "))
        if fileCount < limit, q.count >= 3, lead.isEmpty, calc == nil, filters.isEmpty { result.lookup = text }
        return result
    }

    // File results past the first five, same ranking, for "show more". Delivered on the main queue.
    func moreFiles(_ text: String, chips: [String] = [], limit: Int = 50, done: @escaping ([Hit]) -> Void) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async {
            var hits: [Hit] = []
            if chips.isEmpty, !text.isEmpty {
                let query = FileQuery(text)
                if query.explicit || Self.hasLiteralName(text, in: self.index) || Calc.answer(text) == nil,
                   let plan = self.filePlan(query, in: self.index) {
                    hits = self.fileHits(plan, skip: SearchResult.fileLimit, limit: limit)
                }
            }
            DispatchQueue.main.async { done(hits) }
        }
    }

    // MARK: query by example

    private func mediaVector(_ path: String) -> [Float]? {
        if let i = index.byPath[path], let r = index.rows(of: i).first(where: { Int(index.rowSrc[$0]) == Src.media.rawValue }) {
            return index.vector(row: r)
        }
        // not indexed (pasted, or outside the indexed folders): ask a short-lived helper that has the encoders
        guard let exe = Bundle.main.executablePath else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["--embed", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let v = String(decoding: data, as: UTF8.self).split(separator: ",").compactMap { Float($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return v.count == DIM ? v : nil
    }

    // Query-by-example must have evidence before deduplication or the five-hit
    // cap. Use actual cosine: stored int8 vectors are only approximately unit
    // length. The distinct floors were checked on synthetic shifted drawings
    // and synthesized speech/paraphrases, not inferred from text-image scores.
    static func similarRanks(in ix: Index, to path: String, vector: [Float], kind: Kind) -> [Ranked] {
        guard vector.count == DIM, let vecs = ix.vecs else { return [] }
        let queryNorm = vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard queryNorm.isFinite, queryNorm > 1e-6 else { return [] }
        let allowed: Set<Kind> = kind == .audio ? [.audio] : (kind == .video ? [.video, .image] : [.image])
        let floor: Float = kind == .audio ? 0.70 : 0.90
        var raw = [Float](repeating: 0, count: ix.rows)
        sb_scan_i8(vector, vecs, ix.rows, &raw)
        var best: [Int: Ranked] = [:]
        for r in 0..<ix.rows where Int(ix.rowSrc[r]) == Src.media.rawValue {
            let e = Int(ix.rowEntry[r])
            guard allowed.contains(ix.entries[e].kind), ix.entries[e].path != path else { continue }
            let norm = r < ix.rowNorm.count ? ix.rowNorm[r] : 0
            guard norm > 0 else { continue }
            let cosine = raw[r] / (queryNorm * norm)
            guard cosine.isFinite, cosine >= floor, cosine > (best[e]?.score ?? -1) else { continue }
            var x = Ranked(i: e, score: min(1, cosine), lex: 0, loc: ix.rowLoc[r], src: Src.media.rawValue)
            x.why.similarity = cosine
            best[e] = x
        }
        var seen = Set<String>()
        return Array(best.values.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return ix.entries[$0.i].path < ix.entries[$1.i].path
        }.filter { seen.insert(ix.entries[$0.i].dupKey).inserted }.prefix(SearchResult.fileLimit))
    }

    func similar(to path: String, done: @escaping (SearchResult) -> Void) {
        queue.async {
            let ix = self.index
            guard let v = self.mediaVector(path), ix.vecs != nil else {
                DispatchQueue.main.async { done(SearchResult(hits: [], note: "Couldn't read that file as an image, video or audio")) }
                return
            }
            // like for like: blank video frames otherwise resemble every picture a little
            let k = FileOps.kind(path)
            let top = Self.similarRanks(in: ix, to: path, vector: v, kind: k)
            let hits = top.map { self.hit($0, copies: 0) }
            DispatchQueue.main.async { done(SearchResult(hits: hits, note: "Similar to \((path as NSString).lastPathComponent)")) }
        }
    }
}
