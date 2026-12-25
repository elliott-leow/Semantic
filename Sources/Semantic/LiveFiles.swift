import Foundation

// Bridge the interval between a file event and the indexer's next name commit.
// Resolve on the load queue. Only durable rows receive IDs, passages and vectors.
struct LiveFiles {
    var paths = Set<String>()
    var roots: [String] = []
    var rules = IndexRules([])

    struct Changes {
        var missing = Set<String>(), missingFolders = Set<String>()
        var added: [String: Entry.Row] = [:]
        mutating func keep(_ path: String) -> Bool {
            if missing.contains(path) || (!missingFolders.isEmpty && Indexer.inside(path, missingFolders)) { return false }
            added.removeValue(forKey: path)
            return true
        }
    }

    // Spotlight fills gaps outside the watched roots too. A fallback must still
    // respect exclusions and inherited ignore files inside those roots.
    func permits(_ path: String, parents: inout [String: Indexer.Start]) -> Bool {
        guard !rules.excluded(path) else { return false }
        guard roots.contains(where: { path.hasPrefix($0 + "/") }) else { return true }
        let dir = parentPath(path)
        guard let start = parents[dir] ?? Indexer.start(dir, roots: roots, rules: rules) else { return false }
        parents[dir] = start
        return !start.ignores.contains(where: { $0.matches(path) })
    }

    func resolve(previous: Index?) -> Changes {
        var changes = Changes()
        var parents: [String: Indexer.Start] = [:]
        for path in paths {
            guard !Indexer.ignorable(path, roots: roots, rules: rules), !roots.contains(path) else { continue }
            let dir = parentPath(path)
            guard permits(path, parents: &parents) else { continue }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            let rv: URLResourceValues
            do {
                rv = try url.resourceValues(forKeys: [.nameKey, .isHiddenKey, .isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey])
            } catch {
                guard (error as NSError).code == NSFileReadNoSuchFileError else { continue }
                changes.missing.insert(path)
                if let previous, let i = previous.byPath[path], previous.entries[i].kind == .folder { changes.missingFolders.insert(path) }
                continue
            }
            let name = url.lastPathComponent
            guard rv.isHidden != true, rv.name == nil || rv.name == name else {
                changes.missing.insert(path)
                continue
            }
            let folder = rv.isDirectory == true && rv.isPackage != true
            if folder && Indexer.skipFolder(path, name: name, rules: rules) { continue }
            let kind: Kind = folder ? .folder : Extract.kind(ext: url.pathExtension.lowercased())
            changes.added[path] = Entry.Row(path: path, name: name, kind: kind,
                mtime: folder ? 0 : rv.contentModificationDate?.timeIntervalSince1970 ?? 0, size: folder ? 0 : rv.fileSize ?? 0,
                snippet: "", parent: dir, folder: nameTokens(dir), reused: nil)
        }
        return changes
    }
}
