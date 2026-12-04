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
        // 10k notes, each a few hundred characters: four discriminating
        // word<digits> tokens plus realistic filler. The filler matters —
        // the naive scan the index replaces costs ~per-byte, so a corpus
        // of 24-character stubs would flatter it.
        let words = ["alpha", "bravo", "charlie", "delta", "echo",
                     "fox", "gold", "hotel", "india", "juliet"]
        let filler = "lorem ipsum dolor sit amet consectetur adipiscing "
            + "elit sed do eiusmod tempor incididunt ut labore et dolore "
            + "magna aliqua enim ad minim veniam quis nostrud exercitation "
            + "ullamco laboris nisi aliquip commodo consequat "
        var rows: [(id: String, content: String, modified: Double)] = []
        rows.reserveCapacity(10_000)
        for i in 0..<10_000 {
            var text = ""
            // n97's discriminating tokens read
            // "hotel0 india1 juliet2 alpha3".
            for j in 0..<4 {
                text += words[(i + j) % words.count]
                    + String((i + j) % 97) + " "
            }
            text += filler
            rows.append(("n\(i)", text, Double(i)))
        }
        let idx = index(rows)
        // The hits are real and honor the modified-desc ranking: note
        // n97's line carries 'alpha3', and n9930 ("alpha36") leads the
        // 'alpha3' prefix hits.
        XCTAssertTrue(idx.query("alpha3", limit: 10_000).contains("n97"))
        XCTAssertEqual(idx.query("alpha3").first, "n9930")

        // The index must beat the whole-corpus lowercase scan it replaces
        // — at any optimization level. The 5 ms device budget holds on the
        // release build; -Onone CI gets a correspondingly looser cap.
        let terms = ["alpha", "alpha3", "charlie echo", "juliet", "delta"]
        func median(_ block: (String) -> Void) -> TimeInterval {
            var samples: [TimeInterval] = []
            for term in terms {
                for _ in 0..<4 {
                    let t0 = Date()
                    block(term)
                    samples.append(Date().timeIntervalSince(t0))
                }
            }
            samples.sort()
            return samples[samples.count / 2]
        }
        _ = idx.query("alpha")   // warm
        let indexed = median { _ = idx.query($0) }
        let naive = median { term in
            _ = rows.filter { $0.content.lowercased().contains(term) }
        }
        XCTAssertLessThan(indexed, naive,
                          "indexed query (\(indexed * 1000) ms) must beat the linear scan (\(naive * 1000) ms)")
        #if DEBUG
        let budget: TimeInterval = 0.05   // -Onone; release gate is 5 ms
        #else
        let budget: TimeInterval = 0.005
        #endif
        XCTAssertLessThan(indexed, budget,
                          "indexed query over 10k notes must stay under \(budget * 1000) ms (median \(indexed * 1000) ms)")
    }
}
