import Foundation

/// One note a merge applied remotely: the index entry's content + ranking
/// stamp in a single value so the sync callback needs no store re-read.
public struct AppliedNote: Sendable, Equatable {
    public var id: String
    public var content: String
    public var modified: Double

    public init(id: String, content: String, modified: Double) {
        self.id = id
        self.content = content
        self.modified = modified
    }
}

/// The in-memory search index: every note's words sit in first-character
/// buckets (`first char -> word -> note ids`), so a word-prefix query is a
/// bucket scan over ~1/26th of the vocabulary plus a set intersection —
/// microseconds at 10k notes. Rebuilt once from the store on a background
/// lane, kept warm by the coalescer (local typing) and the merge callback
/// (pulled edits). When a term produces no word-prefix candidates at all,
/// a full-term substring pass over the lowercase contents preserves the
/// old LIKE behavior for mid-word hits.
public final class NoteSearchIndex: @unchecked Sendable {
    private let lock = NSLock()
    /// first char -> indexed word -> ids containing that word.
    private var byWord: [Character: [String: Set<String>]] = [:]
    /// id -> lowercased content (the substring fallback corpus).
    private var contents: [String: String] = [:]
    /// id -> modified (result ranking, newest first).
    private var modified: [String: Double] = [:]
    /// id -> its indexed words (clean remove/upsert).
    private var wordsByID: [String: Set<String>] = [:]
    /// True once the initial build (or first upsert) has run — callers use
    /// the SQLite path until the in-memory corpus is populated.
    public private(set) var isPopulated = false

    public init() {}

    /// Word tokens: same splitting rule as the store's FTS query path —
    /// runs of letters+numbers, lowercased.
    static func tokens(_ text: String) -> [String] {
        return text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    public func upsert(id: String, content: String, modified m: Double) {
        let words = Set(Self.tokens(content))
        lock.lock()
        defer { lock.unlock() }
        if let old = wordsByID[id] {
            for w in old {
                if let c = w.first {
                    byWord[c]?[w]?.remove(id)
                }
            }
        }
        wordsByID[id] = words
        for w in words {
            if let c = w.first {
                byWord[c, default: [:]][w, default: []].insert(id)
            }
        }
        contents[id] = content.lowercased()
        modified[id] = m
        isPopulated = true
    }

    public func upsertAll(_ applied: [AppliedNote]) {
        for a in applied {
            upsert(id: a.id, content: a.content, modified: a.modified)
        }
    }

    public func remove(id: String) {
        lock.lock()
        defer { lock.unlock() }
        if let old = wordsByID[id] {
            for w in old {
                if let c = w.first {
                    byWord[c]?[w]?.remove(id)
                }
            }
        }
        wordsByID[id] = nil
        contents[id] = nil
        modified[id] = nil
    }

    /// Full rebuild from store rows. The maps are built outside the lock
    /// and swapped atomically, so concurrent queries never see a
    /// half-built index.
    public func replaceAll(
        _ rows: [(id: String, content: String, modified: Double)]) {
        var buckets: [Character: [String: Set<String>]] = [:]
        var contents: [String: String] = [:]
        var modified: [String: Double] = [:]
        var wordsByID: [String: Set<String>] = [:]
        for row in rows {
            contents[row.id] = row.content.lowercased()
            modified[row.id] = row.modified
            let words = Set(Self.tokens(row.content))
            wordsByID[row.id] = words
            for w in words {
                if let c = w.first {
                    buckets[c, default: [:]][w, default: []].insert(row.id)
                }
            }
        }
        lock.lock()
        self.byWord = buckets
        self.contents = contents
        self.modified = modified
        self.wordsByID = wordsByID
        self.isPopulated = true
        lock.unlock()
    }

    /// Note ids matching the term, newest-modified first, capped at
    /// `limit`. Word-prefix AND across tokens (the FTS5 prefix semantic);
    /// an empty candidate set falls back to the whole-term substring pass.
    public func query(_ term: String, limit: Int = 200) -> [String] {
        let tokens = Self.tokens(term)
        guard !tokens.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var candidate: Set<String>?
        for t in tokens {
            guard let c = t.first else { continue }
            var hit: Set<String> = []
            for (word, ids) in byWord[c] ?? [:] where word.hasPrefix(t) {
                hit.formUnion(ids)
            }
            candidate = candidate.map { $0.intersection(hit) } ?? hit
            if candidate?.isEmpty == true { break }
        }
        var ids = candidate ?? []
        if ids.isEmpty {
            let needle = term.lowercased()
            ids = Set(contents.lazy
                .filter { $0.value.contains(needle) }
                .map { $0.key })
        }
        // Rank newest-first: resolve each id's stamp ONCE (a dictionary
        // lookup inside the comparator would cost O(n log n) lookups).
        let ranked = ids.map { (id: $0, m: modified[$0] ?? 0) }
            .sorted { $0.m > $1.m }
        return ranked.prefix(limit).map { $0.id }
    }
}
