import CryptoKit
import Foundation

// Only file and app metadata. The file stamp changes in the same transaction as
// the rows. A new clip, source refresh or vector update cannot invalidate it.
final class NameCache {
    let url: URL
    private let queue = DispatchQueue(label: "semantic.names-cache", qos: .utility)
    private var saved: Data?
    private let automatic: Bool
    private static let version = Data("SemanticNames1".utf8)
    init(url: URL = URL(fileURLWithPath: Paths.support + "/names.cache"), automatic: Bool = false) {
        self.url = url
        self.automatic = automatic
    }

    // Share a single prepared token list among all children of a directory.
    // Fixed-width numbers and length-prefixed UTF-8 also handle tabs and newlines.
    func write(_ rows: [Entry], ids: [Int64: Int], stamp: Data) {
        var data = Self.version + stamp
        var folders: [Data: UInt32] = [:]
        func number<T: FixedWidthInteger>(_ n: T) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
        func string(_ s: String) { number(UInt32(s.utf8.count)); data.append(contentsOf: s.utf8) }
        var keys = [Int64](repeating: 0, count: rows.count)
        for (id, i) in ids { keys[i] = id }
        for (i, e) in rows.enumerated() where e.kind.isFile {
            let dir = parentPath(e.path)
            let key = Data(dir.utf8) // distinguish canonically equivalent paths
            if let id = folders[key] { number(id) }
            else {
                let id = UInt32(folders.count)
                number(UInt32.max)
                string(dir)
                number(UInt32(e.pathTokens.count))
                for token in e.pathTokens { string(token) }
                folders[key] = id
            }
            number(keys[i]); number(UInt8(e.kind.rawValue)); number(e.mtime.bitPattern); number(Int64(e.size))
            string(e.path); string(e.name)
        }
        data.append(contentsOf: SHA256.hash(data: data))
        let tmp = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(tmp.path, url.path) != 0 { try? FileManager.default.removeItem(at: tmp) }
    }

    func schedule(_ rows: [Entry], ids: [Int64: Int], stamp: Data) {
        guard automatic else { return }
        queue.async {
            guard self.saved != stamp else { return }
            self.write(rows, ids: ids, stamp: stamp)
            self.saved = stamp
        }
    }

    struct Rows {
        var input: [Entry.Row] = []
        var ids: [Int64] = []
    }

    func read(_ stamp: Data) -> Rows? {
        let header = Self.version + stamp
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= header.count + 32, data.starts(with: header),
              data.suffix(32).elementsEqual(SHA256.hash(data: data.dropLast(32))) else { return nil }
        return data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Rows? in
            var offset = header.count, rows = Rows(), folders: [(String, [String])] = []
            let end = b.count - 32
            func number<T: FixedWidthInteger>(_ type: T.Type) -> T? {
                guard offset + MemoryLayout<T>.size <= end else { return nil }
                defer { offset += MemoryLayout<T>.size }
                return T(littleEndian: b.loadUnaligned(fromByteOffset: offset, as: T.self))
            }
            func string() -> String? {
                guard let n = number(UInt32.self), offset + Int(n) <= end else { return nil }
                defer { offset += Int(n) }
                return String(decoding: b[offset..<(offset + Int(n))], as: UTF8.self)
            }
            while offset < end {
                guard let ref = number(UInt32.self) else { return nil }
                let dir: (String, [String])
                if ref == .max {
                    guard let parent = string(), let n = number(UInt32.self) else { return nil }
                    var tokens: [String] = []
                    for _ in 0..<n { guard let t = string() else { return nil }; tokens.append(t) }
                    dir = (parent, tokens)
                    folders.append(dir)
                } else {
                    guard Int(ref) < folders.count else { return nil }
                    dir = folders[Int(ref)]
                }
                guard let id = number(Int64.self), let k = number(UInt8.self), let kind = Kind(rawValue: Int(k)), kind.isFile,
                      let time = number(UInt64.self), let size = number(Int64.self), let path = string(), let name = string() else { return nil }
                rows.ids.append(id)
                rows.input.append(Entry.Row(path: path, name: name, kind: kind, mtime: Double(bitPattern: time),
                    size: Int(size), snippet: "", parent: dir.0, folder: dir.1, reused: nil))
            }
            return rows
        }
    }
}
