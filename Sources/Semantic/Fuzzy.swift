import Foundation

extension Engine {
    // Keep approximate matches below a literal prefix, and out of action target resolution.
    static func filenameScore(_ x: LexQuery, _ e: Entry) -> Float {
        let score = lex(x, e)
        guard score < 0.5, e.kind.isFile, e.kind != .app, !x.slash, x.qtAscii, e.ascii,
              (1...4).contains(x.qt.count), x.len >= 3 else { return score }
        if x.qt.count == 1, x.q == x.qt[0], !x.tokenHasDigits {
            if bytesPrefix(e.initials, x.q) { return 0.54 }
            if x.len >= 4, compressed(x.q, e.stem) { return 0.53 }
        }
        for term in x.qt {
            guard e.words.contains(where: { word in
                if bytesPrefix(word, term) { return true }
                let n = term.utf8.count
                guard n >= 3, term.utf8.first == word.utf8.first || n >= 7 else { return false }
                if n < word.utf8.count, compressed(term, word) { return true }
                guard n >= 7, abs(n - word.utf8.count) <= 2,
                      term.utf8.allSatisfy({ $0 >= 97 }), word.utf8.allSatisfy({ $0 >= 97 }) else { return false }
                var a = term, b = word
                return a.withUTF8 { x in b.withUTF8 { y in twoEdits(x, y) } }
            }) else { return score }
        }
        return 0.50
    }

    // Match a run from the start of each word. Vowels can be omitted. A partial
    // word can jump to the next boundary after at least two matching letters.
    private static func compressed(_ query: String, _ name: String) -> Bool {
        guard let first = query.utf8.first, name.utf8.first == first, name.utf8.count > query.utf8.count else { return false }
        var q = query.utf8.makeIterator(), next = q.next(), run = 0, skipping = false
        for c in name.utf8 {
            if c < 97 {
                if c &- 48 < 10 || run < 2 { return false }
                skipping = false
            } else if !skipping {
                if next == c {
                    next = q.next()
                    if next == nil { return true }
                    run += 1
                } else if c != 97 && c != 101 && c != 105 && c != 111 && c != 117 {
                    if run < 2 { return false }
                    skipping = true
                }
            }
        }
        return false
    }

    // Branch only at the first difference. Each suffix then needs at most one edit.
    private static func twoEdits(_ a: UnsafeBufferPointer<UInt8>, _ b: UnsafeBufferPointer<UInt8>) -> Bool {
        let n = min(a.count, b.count)
        var i = 0
        while i < n && a[i] == b[i] { i += 1 }
        if i == n { return true }
        func tail(_ x: Int, _ y: Int) -> Bool {
            abs((a.count - x) - (b.count - y)) <= 1 && oneEdit(a[x...], b[y...])
        }
        return tail(i + 1, i + 1) || tail(i, i + 1) || tail(i + 1, i) ||
            (i + 1 < n && a[i] == b[i + 1] && b[i] == a[i + 1] && tail(i + 2, i + 2))
    }
}
