import AppKit

// Scheduler state; AppDelegate is an extension here, so it lives beside it (main thread only).
private enum Watch {
    static var dirs = Set<String>()   // folders with changed entries since the last run started
    static var rescan = false         // FSEvents lost track (dropped events, root moved): walk everything
    static var apps = false           // an application folder changed since the last run started
    static var missingApps: [String] = [] // apps on disk but not in the index, as of the last time the bar was opened
    static var timer: Timer?          // the one pending debounce
    static var live = LiveFiles()
    static var running = Set<String>()  // events covered by the current indexing pass
    static var roots: [String] { live.roots }

    static func publish() {
        var snapshot = live
        snapshot.paths.formUnion(running)
        Engine.shared.setLiveFiles(snapshot)
    }
    static var home: DispatchSourceFileSystemObject?
    static var store: Store?          // one read-only connection for progress polling
    static let maxDirs = 400          // beyond this a full walk is cheaper than listing each folder
    static var generation: String??   // meta "generation" as of the last reload; nil before one
    static var dirty = false          // a reload was skipped because the bar was hidden
    static var packages: [String: Bool] = [:] // folder -> is a package, for the file watcher

    // The outermost package that `path` lies strictly inside, if any. Only names with an extension are
    // looked at: that is how packages are recognised, and it keeps the check to a few cached lookups.
    static func package(containing path: String) -> String? {
        guard let base = roots.filter({ path.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else { return nil }
        var p = base
        for comp in path.dropFirst(base.count + 1).split(separator: "/").dropLast() {
            p += "/" + comp
            guard comp.contains(".") else { continue }
            if let known = packages[p] { if known { return p } else { continue } }
            guard let isPackage = Indexer.isPackage(p) else { continue } // gone: its parent's event covers it
            if packages.count > 10_000 { packages.removeAll() }
            packages[p] = isPackage
            if isPackage { return p }
        }
        return nil
    }
}

// When the indexer child process runs, and how the bar learns about its progress.
extension AppDelegate {
    // nil paths: full walk of every root (launch, hourly). Paths: rescan only those folders.
    func startIndexer(paths: [String]? = nil, rebuild: Bool = false) {
        guard !indexingPaused, let exe = Bundle.main.executablePath else { return }
        guard indexer == nil else {
            // a full request waits for the current run; changed folders are still in Watch.dirs
            if paths == nil { pendingIndex = true }
            return
        }
        var args = rebuild ? ["--index", "--full"] : ["--index"]
        if let paths {
            let list = Paths.tmp + "/changed-folders.txt"
            guard (try? paths.joined(separator: "\n").write(toFile: list, atomically: true, encoding: .utf8)) != nil else {
                startIndexer()
                return
            }
            args += ["--paths", list]
        }
        if !rebuild {
            Watch.dirs.removeAll()
            Watch.rescan = false
            Watch.apps = false // every run lists the application folders
        }
        lastIndexRun = Date()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.qualityOfService = .utility
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.indexer = nil
                self.progressTimer?.invalidate()
                self.bar.status = ""
                Watch.running.removeAll()
                Watch.publish()
                // a run cut short may have written rows without bumping the generation
                if rebuild { Engine.shared.reloadIndex() }
                else { self.reloadIndex(ifChanged: p.terminationReason == .exit && p.terminationStatus == 0, deferIfHidden: true) }
                if self.pendingIndex { self.pendingIndex = false; self.startIndexer() }
                else if !rebuild && (Watch.rescan || !Watch.dirs.isEmpty || Watch.apps) { self.scheduleChangedRun() }
            }
        }
        guard (try? p.run()) != nil else {
            if rebuild { Toast.show("✗ Could not start the indexer", seconds: 4) }
            return
        }
        indexer = p
        Watch.running.formUnion(Watch.live.paths)
        Watch.live.paths.removeAll()
        if rebuild {
            Toast.show("Rebuilding the index…")
            progressTimer?.invalidate()
            menuBar?.refresh()
        }
        ticks = 0
        // names are published within a fraction of a second; an open bar picks them up before the first tick
        for delay in [0.4, 1.0] where !rebuild {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.indexer === p else { return }
                self.reloadIndex(ifChanged: true, deferIfHidden: true)
            }
        }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            if Watch.store == nil { Watch.store = Store(readonly: true) }
            guard let self, let s = Watch.store?.metaString("progress") else { return }
            self.bar.status = "Indexing \(s)"
            if rebuild { return } // keep the old results until a rebuild completes
            self.ticks += 1
            // surface new results while indexing; a hidden bar catches up when it is shown
            if self.ticks == 1 || self.ticks % 8 == 0 {
                self.reloadIndex(ifChanged: true, deferIfHidden: true)
            }
        }
    }

    // The indexer and the clipboard history write meta "generation" after changing rows, so an unchanged
    // value means the loaded index is current. It is read before reloading: a later write changes it again.
    // `deferIfHidden`: loading every row and vector is the costliest thing the idle bar does, so a hidden
    // bar only marks the index stale and reloads it when it is next shown.
    func reloadIndex(ifChanged: Bool = false, deferIfHidden: Bool = false) {
        if Watch.store == nil { Watch.store = Store(readonly: true) }
        let gen = Watch.store.map { $0.metaString("generation") }
        if ifChanged, let gen, let last = Watch.generation, gen == last { Watch.dirty = false; return }
        if deferIfHidden, !bar.isVisible { Watch.dirty = true; return }
        Watch.generation = gen
        Watch.dirty = false
        Engine.shared.reloadIndex()
    }

    func reloadIfDirty() {
        if !indexingPaused && (!Watch.live.paths.isEmpty || !Watch.running.isEmpty) {
            Watch.publish()
            reloadIndex()
        } else if Watch.dirty { reloadIndex() }
    }

    // One debounce for every batch of events while the bar is hidden: at least 5 s, and runs start at most
    // once a minute. While it is open someone is waiting to find what just changed, so runs start at once.
    private func scheduleChangedRun() {
        if bar.isVisible { runChanged(); return }
        guard Watch.timer == nil else { return }
        let wait = max(5, 60 - Date().timeIntervalSince(lastIndexRun))
        Watch.timer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Watch.timer = nil
            self?.runChanged()
        }
    }

    // the pending changes, now; an app change alone lists the application folders and no other folder
    private func runChanged() {
        Watch.timer?.invalidate()
        Watch.timer = nil
        guard indexer == nil else { return } // the termination handler reschedules
        if Watch.rescan || Watch.dirs.count > Watch.maxDirs { startIndexer() }
        else if !Watch.dirs.isEmpty || Watch.apps { startIndexer(paths: Watch.dirs.sorted()) }
    }

    // The bar was just opened. Pending FSEvents are flushed, changes
    // waiting on the debounce start now, and the application folders are listed again: an app installed since
    // the last run starts one even if no file event was seen. Only folders known to have changed are listed,
    // so this costs a few directory reads however large the index is.
    func catchUp() {
        if let s = stream { FSEventStreamFlushAsync(s) }
        if Watch.rescan || !Watch.dirs.isEmpty || Watch.apps { runChanged() }
        DispatchQueue.global(qos: .userInitiated).async {
            let missing = Engine.shared.unindexed(Indexer.appPaths())
            DispatchQueue.main.async {
                // once per new set, so an app the indexer cannot add does not start a run on every show
                guard missing != Watch.missingApps else { return }
                Watch.missingApps = missing
                guard !missing.isEmpty else { return }
                log("not yet indexed: \(missing.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))")
                Watch.apps = true
                self.runChanged()
            }
        }
    }

    fileprivate func filesChanged(_ dirs: [String], rescan: Bool, apps: Bool) {
        if rescan { Watch.rescan = true }
        if apps { Watch.apps = true }
        Watch.dirs.formUnion(dirs)
        if Watch.rescan || !Watch.dirs.isEmpty || Watch.apps { scheduleChangedRun() }
    }

    func watchFiles() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
        let roots = Indexer.roots()
        Watch.live = LiveFiles(roots: roots, rules: IndexRules(config.excludes ?? []))
        Watch.packages.removeAll()
        Watch.publish()
        watchHome()
        let cb: FSEventStreamCallback = { _, _, n, paths, flags, _ in
            // kFSEventStreamCreateFlagUseCFTypes: the paths are a CFArray of CFString
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let lost = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                                               kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
            let changed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
            var dirs: [String] = [], rescan = false, apps = false, fresh = false
            for i in 0..<min(n, list.count) {
                if flags[i] & lost != 0 { rescan = true; continue }
                let p = list[i]
                // an app installed, removed or replaced; churn inside a bundle (updaters, caches) is not
                if Indexer.appEntry(p) { apps = true }
                // a file event names the item; its folder is what gets listed again
                guard !Indexer.ignorable(p, roots: Watch.roots, rules: Watch.live.rules) else { continue }
                let dir = (p as NSString).deletingLastPathComponent
                if let pkg = Watch.package(containing: p) {
                    // a package is indexed as one file, and only its direct entries change its date; churn deeper
                    // inside (a Photos library's databases, an app's caches) would otherwise start a run every minute
                    if dir == pkg { dirs.append((pkg as NSString).deletingLastPathComponent) }
                    continue
                }
                dirs.append(Watch.roots.contains(p) ? p : dir)
                if flags[i] & changed != 0, Watch.live.paths.count < 1024 {
                    Watch.live.paths.insert(p)
                    fresh = true
                }
            }
            if fresh, let app = AppDelegate.shared, app.bar.isVisible, !app.indexingPaused {
                Watch.publish()
                Engine.shared.reloadIndex()
            }
            AppDelegate.shared?.filesChanged(dirs, rescan: rescan, apps: apps)
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
        // the writable application folders too (the system ones change only with macOS updates)
        let watched = roots + Indexer.appFolders.map(\.dir).filter { !$0.hasPrefix("/System/") && FileManager.default.fileExists(atPath: $0) }
        guard let s = FSEventStreamCreate(nil, cb, nil, watched as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.18,
                                          FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    // Default roots are the visible folders in ~: a new or removed one re-creates the stream and walks everything.
    private func watchHome() {
        guard config.roots == nil, Watch.home == nil else { return }
        let fd = open(Paths.home, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, Indexer.roots() != Watch.roots else { return }
            self.watchFiles()
            self.startIndexer()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        Watch.home = src
    }
}
