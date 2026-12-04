import XCTest
@testable import OmacatchCore

final class SearchIndexTests: XCTestCase {
    private func index(_ rows: [(id: String, content: String, modified: Double)])
        -> NoteSearchIndex {
        let idx = NoteSearchIndex()
        idx.replaceAll(rows)
        return idx
    }

    func testWordPrefixQueryHits() {
        let idx = index([
            ("a", "the quick brown fox", 10),
            ("b", "lazy dog sleeps", 20),
            ("c", "foxes and hounds", 30),
        ])
        XCTAssertEqual(idx.query("qui"), ["a"])
        XCTAssertEqual(Set(idx.query("fox")), ["a", "c"])
        XCTAssertEqual(idx.query("fox hound"), ["c"],
                       "prefix AND across tokens, like the FTS path")
        XCTAssertTrue(idx.isPopulated)
    }

    func testRankingIsNewestModifiedFirst() {
        let idx = index([
            ("old", "match me", 10),
            ("new", "match me", 30),
            ("mid", "match me", 20),
        ])
        XCTAssertEqual(idx.query("match"), ["new", "mid", "old"])
    }

    func testSubstringFallbackForMidWordTerm() {
        let idx = index([
            ("a", "omacatch sync service", 10),
            ("b", "nothing alike", 20),
        ])
        // "acatch" is not a word prefix; the whole-term substring pass is
        // what the old LIKE '%acatch%' would have found.
        XCTAssertEqual(idx.query("acatch"), ["a"])
    }

    func testUpsertReflectsEditsAndRemove() {
        let idx = index([("a", "first rough words", 10)])
        XCTAssertEqual(idx.query("first"), ["a"])
        idx.upsert(id: "a", content: "rewritten completely", modified: 11)
        XCTAssertEqual(idx.query("rewritten"), ["a"])
        XCTAssertEqual(idx.query("first"), [],
                       "a retyped note must not keep stale hits")
        idx.remove(id: "a")
        XCTAssertEqual(idx.query("rewritten"), [])
    }

    func testEmptyTermReturnsNothing() {
        let idx = index([("a", "something", 10)])
        XCTAssertEqual(idx.query(""), [])
    }

    func testTenThousandNotesQueryStaysUnderFiveMs() {
        // 10k notes, ~40 words each — a realistic note corpus.
        let words = ["alpha", "bravo", "charlie", "delta", "echo",
                     "fox", "gold", "hotel", "india", "juliet"]
        var rows: [(id: String, content: String, modified: Double)] = []
        rows.reserveCapacity(10_000)
        for i in 0..<10_000 {
            var text = ""
            // Four word<digits> tokens per note: n97 reads
            // "hotel0 india1 juliet2 alpha3".
            for j in 0..<4 {
                text += words[(i + j) % words.count]
                    + String((i + j) % 97) + " "
            }
            rows.append(("n\(i)", text, Double(i)))
        }
        let idx = index(rows)
        // Warm once, then the median of repeated word-prefix queries must
        // stay under the 5 ms budget.
        _ = idx.query("alpha")
        var samples: [TimeInterval] = []
        for term in ["alpha", "alpha3", "charlie echo", "juliet", "delta"] {
            for _ in 0..<4 {
                let t0 = Date()
                _ = idx.query(term)
                samples.append(Date().timeIntervalSince(t0))
            }
        }
        samples.sort()
        let median = samples[samples.count / 2]
        XCTAssertLessThan(median, 0.005,
                          "indexed query over 10k notes must stay under 5 ms (median \(median * 1000) ms)")
        // And the hits are real: note n97's line carries 'alpha3'.
        XCTAssertTrue(idx.query("alpha3").contains("n97"))
    }
}
