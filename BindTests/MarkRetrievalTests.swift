import Foundation
import Testing
@testable import Bind

/// Q7 (2026-11-11): does indexing a mark's context (section, headings, the words around it, the source's name) help
/// an agent find marks with keyword search, before any embeddings? A fixed corpus of 50 marks across five sources and
/// 32 queries written the way an agent passes `text` to `find_marks`, in four kinds:
/// - `words`: shares words with the quote or note;
/// - `place`: names a chapter, heading or book, and maybe a topic word;
/// - `note`: matches what the user wrote in the note;
/// - `paraphrase`: same idea, different words (keyword search's known blind spot; embeddings territory).
/// It prints recall@5 and MRR per configuration and kind, and checks only what the decision rests on.
struct MarkRetrievalTests {
    struct Mark {
        let key: String, source: String, section: String?, headings: [String], quote: String, prefix: String, suffix: String, note: String?
    }

    struct Query { let text: String, kind: String, relevant: Set<String> }

    static let marks: [Mark] = [
        // Algorithms.pdf
        .init(key: "a1", source: "Algorithms", section: "Chapter 2 · Recursion", headings: [], quote: "Every recursive procedure needs a case that returns without calling itself.", prefix: "smaller instances. ", suffix: " Otherwise the stack grows", note: nil),
        .init(key: "a2", source: "Algorithms", section: "Chapter 2 · Recursion", headings: [], quote: "The call tree for the naive Fibonacci has exponentially many nodes.", prefix: "repeated work: ", suffix: " Most of them recompute", note: "draw this tree for n = 5"),
        .init(key: "a3", source: "Algorithms", section: "Chapter 2 · Recursion", headings: [], quote: "A tail call can reuse the current frame.", prefix: "languages that support it, ", suffix: " so the depth stays constant", note: nil),
        .init(key: "a4", source: "Algorithms", section: "Chapter 3 · Sorting", headings: [], quote: "Merge sort splits the array in half, sorts each half, and merges them in linear time.", prefix: "divide and conquer. ", suffix: " The recurrence is T(n) = 2T", note: nil),
        .init(key: "a5", source: "Algorithms", section: "Chapter 3 · Sorting", headings: [], quote: "Quicksort degrades to quadratic time when the pivot is always the smallest element.", prefix: "worst case. ", suffix: " Randomizing the pivot avoids", note: "why does randomizing fix it?"),
        .init(key: "a6", source: "Algorithms", section: "Chapter 3 · Sorting", headings: [], quote: "No comparison sort can beat n log n comparisons in the worst case.", prefix: "decision tree argument: ", suffix: " Counting sort sidesteps this", note: nil),
        .init(key: "a7", source: "Algorithms", section: "Chapter 4 · Graphs", headings: [], quote: "Breadth-first search finds shortest paths in an unweighted graph.", prefix: "queue of frontier vertices. ", suffix: " With weights we need Dijkstra", note: nil),
        .init(key: "a8", source: "Algorithms", section: "Chapter 4 · Graphs", headings: [], quote: "Dijkstra's algorithm fails when an edge weight is negative.", prefix: "greedy choice. ", suffix: " Bellman-Ford handles that case", note: "revisit before the exam"),
        .init(key: "a9", source: "Algorithms", section: "Chapter 4 · Graphs", headings: [], quote: "A topological order exists only if the graph has no directed cycle.", prefix: "scheduling tasks. ", suffix: " Depth-first finishing times", note: nil),
        .init(key: "a10", source: "Algorithms", section: "Chapter 5 · Dynamic Programming", headings: [], quote: "Store each subproblem's answer the first time it is computed.", prefix: "top-down approach: ", suffix: " Later calls look it up", note: "memoization"),
        .init(key: "a11", source: "Algorithms", section: "Chapter 5 · Dynamic Programming", headings: [], quote: "Optimal substructure means an optimal solution contains optimal solutions to its subproblems.", prefix: "two properties. ", suffix: " Overlapping subproblems is", note: nil),
        .init(key: "a12", source: "Algorithms", section: "Chapter 5 · Dynamic Programming", headings: [], quote: "The knapsack table has one row per item and one column per capacity.", prefix: "bottom-up. ", suffix: " Each cell takes the better", note: nil),
        // Fluent Python.pdf
        .init(key: "p1", source: "Fluent Python", section: "Part I · The Data Model", headings: [], quote: "Special methods are meant to be called by the interpreter, not by you.", prefix: "dunder methods. ", suffix: " You write len(x), not", note: nil),
        .init(key: "p2", source: "Fluent Python", section: "Part I · The Data Model", headings: [], quote: "Implementing __getitem__ is enough to make an object iterable and sliceable.", prefix: "the card deck example. ", suffix: " Python falls back to", note: "surprising"),
        .init(key: "p3", source: "Fluent Python", section: "Part II · Functions as Objects", headings: [], quote: "A closure keeps the bindings of free variables that existed when the function was defined.", prefix: "averager example. ", suffix: " nonlocal lets you rebind", note: nil),
        .init(key: "p4", source: "Fluent Python", section: "Part II · Functions as Objects", headings: [], quote: "Decorators run right after the decorated function is defined, usually at import time.", prefix: "registration decorators. ", suffix: " This is import time versus", note: "explain import time vs run time"),
        .init(key: "p5", source: "Fluent Python", section: "Part III · Iterators and Generators", headings: [], quote: "A generator function returns a generator object without running its body.", prefix: "yield keyword. ", suffix: " The body runs on next()", note: nil),
        .init(key: "p6", source: "Fluent Python", section: "Part III · Iterators and Generators", headings: [], quote: "Every iterator is iterable, but not every iterable is an iterator.", prefix: "the distinction. ", suffix: " An iterable builds a new", note: nil),
        .init(key: "p7", source: "Fluent Python", section: "Part IV · Concurrency", headings: [], quote: "The GIL lets only one thread execute Python bytecode at a time.", prefix: "CPython detail. ", suffix: " I/O releases it, so threads", note: "so threads only help with I/O"),
        .init(key: "p8", source: "Fluent Python", section: "Part IV · Concurrency", headings: [], quote: "An event loop runs coroutines cooperatively, switching only at await points.", prefix: "asyncio. ", suffix: " Blocking calls freeze the", note: nil),
        .init(key: "p9", source: "Fluent Python", section: "Part IV · Concurrency", headings: [], quote: "Use processes, not threads, for CPU-bound work in Python.", prefix: "concurrent.futures. ", suffix: " ProcessPoolExecutor sidesteps", note: nil),
        .init(key: "p10", source: "Fluent Python", section: "Part II · Functions as Objects", headings: [], quote: "Mutable default arguments are evaluated once and shared between calls.", prefix: "a common bug. ", suffix: " Use None as the default", note: "bit me in the scraper"),
        // Linear Algebra (a note with headings)
        .init(key: "l1", source: "Linear Algebra", section: nil, headings: ["Eigenvalues"], quote: "An eigenvector keeps its direction when the matrix is applied; only its length changes.", prefix: "## Eigenvalues\n", suffix: " The factor is the eigenvalue", note: nil),
        .init(key: "l2", source: "Linear Algebra", section: nil, headings: ["Eigenvalues"], quote: "The characteristic polynomial is det(A - λI) = 0.", prefix: "To find them, solve ", suffix: " Its roots are", note: nil),
        .init(key: "l3", source: "Linear Algebra", section: nil, headings: ["Eigenvalues", "Diagonalization"], quote: "A matrix is diagonalizable when it has a full set of independent eigenvectors.", prefix: "change of basis. ", suffix: " Then A = PDP⁻¹", note: "check with a rotation matrix"),
        .init(key: "l4", source: "Linear Algebra", section: nil, headings: ["SVD"], quote: "Any matrix factors into a rotation, a scaling, and another rotation.", prefix: "## SVD\n", suffix: " The scaling entries are", note: nil),
        .init(key: "l5", source: "Linear Algebra", section: nil, headings: ["SVD"], quote: "Keeping the largest singular values gives the best low-rank approximation.", prefix: "Eckart–Young: ", suffix: " This is image compression", note: "PCA uses this"),
        .init(key: "l6", source: "Linear Algebra", section: nil, headings: ["Least squares"], quote: "The normal equations are AᵀAx = Aᵀb.", prefix: "projection onto the column space. ", suffix: " QR is more stable", note: nil),
        .init(key: "l7", source: "Linear Algebra", section: nil, headings: ["Least squares"], quote: "The residual is orthogonal to the column space at the solution.", prefix: "geometric view. ", suffix: " That is why the", note: nil),
        .init(key: "l8", source: "Linear Algebra", section: nil, headings: ["Determinants"], quote: "The determinant is the factor by which the transformation scales volume.", prefix: "## Determinants\n", suffix: " A zero determinant flattens", note: nil),
        // Distributed Systems.pdf
        .init(key: "d1", source: "Distributed Systems", section: "Chapter 8 · Consensus", headings: [], quote: "A leader must hear from a majority before an entry counts as committed.", prefix: "Raft's rule: ", suffix: " A minority partition cannot", note: nil),
        .init(key: "d2", source: "Distributed Systems", section: "Chapter 8 · Consensus", headings: [], quote: "No deterministic protocol can guarantee agreement if even one process may crash in an asynchronous system.", prefix: "the FLP result. ", suffix: " Real systems use timeouts", note: "how do real systems get around this?"),
        .init(key: "d3", source: "Distributed Systems", section: "Chapter 8 · Consensus", headings: [], quote: "Terms act as a logical clock that exposes stale leaders.", prefix: "election. ", suffix: " A node with an older term", note: nil),
        .init(key: "d4", source: "Distributed Systems", section: "Chapter 5 · Replication", headings: [], quote: "With asynchronous replication a failover can lose writes the old leader had acknowledged.", prefix: "durability trade-off. ", suffix: " Semi-synchronous keeps one", note: nil),
        .init(key: "d5", source: "Distributed Systems", section: "Chapter 5 · Replication", headings: [], quote: "Read-your-writes consistency means a user always sees their own updates.", prefix: "replication lag. ", suffix: " Route their reads to the", note: nil),
        .init(key: "d6", source: "Distributed Systems", section: "Chapter 5 · Replication", headings: [], quote: "Quorum reads and writes overlap when w + r > n.", prefix: "leaderless. ", suffix: " Sloppy quorums break this", note: "compare with Raft majority"),
        .init(key: "d7", source: "Distributed Systems", section: "Chapter 9 · Time and Clocks", headings: [], quote: "Wall clocks on different machines drift, so timestamps cannot order events safely.", prefix: "NTP helps but ", suffix: " Last-write-wins loses data", note: nil),
        .init(key: "d8", source: "Distributed Systems", section: "Chapter 9 · Time and Clocks", headings: [], quote: "A Lamport timestamp increases on every event and on every message received.", prefix: "logical clocks. ", suffix: " It gives a total order", note: nil),
        .init(key: "d9", source: "Distributed Systems", section: "Chapter 7 · Transactions", headings: [], quote: "Snapshot isolation still allows write skew.", prefix: "anomalies. ", suffix: " Two doctors going off call", note: "explain write skew"),
        .init(key: "d10", source: "Distributed Systems", section: "Chapter 7 · Transactions", headings: [], quote: "Two-phase commit blocks if the coordinator crashes after prepare.", prefix: "atomic commit. ", suffix: " Participants hold their locks", note: nil),
        // Learning journal (a note)
        .init(key: "j1", source: "Learning journal", section: nil, headings: ["Week 3"], quote: "I keep confusing memoization with tabulation.", prefix: "## Week 3\n", suffix: " Top-down vs bottom-up", note: nil),
        .init(key: "j2", source: "Learning journal", section: nil, headings: ["Week 3"], quote: "Drawing the recursion tree made the exponential cost obvious.", prefix: "Fibonacci again. ", suffix: " Next: try coin change", note: nil),
        .init(key: "j3", source: "Learning journal", section: nil, headings: ["Week 4"], quote: "Raft finally clicked once I traced a split vote by hand.", prefix: "## Week 4\n", suffix: " Randomized timeouts are", note: "turn this into a practice question"),
        .init(key: "j4", source: "Learning journal", section: nil, headings: ["Week 4"], quote: "Asyncio is not faster for CPU work; it only overlaps waiting.", prefix: "scraper rewrite. ", suffix: " Moved parsing to processes", note: nil),
        .init(key: "j5", source: "Learning journal", section: nil, headings: ["Week 5"], quote: "SVD shows up everywhere: compression, PCA, recommender systems.", prefix: "## Week 5\n", suffix: " Need to redo the proof", note: nil),
        .init(key: "j6", source: "Learning journal", section: nil, headings: ["Week 5"], quote: "Still unsure why eigenvalues of a rotation are complex.", prefix: "linear algebra. ", suffix: " Ask in office hours", note: nil),
        .init(key: "j7", source: "Learning journal", section: nil, headings: ["Goals"], quote: "Be able to explain consensus and replication in an interview.", prefix: "## Goals\n", suffix: " Also dynamic programming", note: nil),
        .init(key: "j8", source: "Learning journal", section: nil, headings: ["Goals"], quote: "Solve one dynamic programming problem a day.", prefix: "interview prep. ", suffix: " Track which ones I", note: nil),
        .init(key: "j9", source: "Learning journal", section: nil, headings: ["Week 6"], quote: "Clock skew bit our logging pipeline: events out of order.", prefix: "## Week 6\n", suffix: " Switched to sequence numbers", note: nil),
        .init(key: "j10", source: "Learning journal", section: nil, headings: ["Week 6"], quote: "Default argument bug again, this time in the config loader.", prefix: "Python. ", suffix: " Remember: None sentinel", note: nil),
    ]

    static let queries: [Query] = [
        // words
        .init(text: "base case recursion", kind: "words", relevant: ["a1"]),
        .init(text: "quicksort pivot worst case", kind: "words", relevant: ["a5"]),
        .init(text: "Dijkstra negative weights", kind: "words", relevant: ["a8"]),
        .init(text: "generator object", kind: "words", relevant: ["p5"]),
        .init(text: "GIL threads", kind: "words", relevant: ["p7", "p9"]),
        .init(text: "majority committed leader", kind: "words", relevant: ["d1"]),
        .init(text: "write skew snapshot isolation", kind: "words", relevant: ["d9"]),
        .init(text: "singular values low-rank approximation", kind: "words", relevant: ["l5"]),
        // place
        .init(text: "dynamic programming chapter", kind: "place", relevant: ["a10", "a11", "a12"]),
        .init(text: "what did I mark in the sorting chapter", kind: "place", relevant: ["a4", "a5", "a6"]),
        .init(text: "consensus chapter", kind: "place", relevant: ["d1", "d2", "d3"]),
        .init(text: "eigenvalues section", kind: "place", relevant: ["l1", "l2", "l3"]),
        .init(text: "SVD", kind: "place", relevant: ["l4", "l5", "j5"]),
        .init(text: "Fluent Python concurrency", kind: "place", relevant: ["p7", "p8", "p9"]),
        .init(text: "week 4 journal", kind: "place", relevant: ["j3", "j4"]),
        .init(text: "replication", kind: "place", relevant: ["d4", "d5", "d6", "j7"]),
        .init(text: "graphs chapter in Algorithms", kind: "place", relevant: ["a7", "a8", "a9"]),
        .init(text: "time and clocks", kind: "place", relevant: ["d7", "d8"]),
        // note
        .init(text: "memoization", kind: "note", relevant: ["a10", "j1"]),
        .init(text: "revisit before the exam", kind: "note", relevant: ["a8"]),
        .init(text: "PCA", kind: "note", relevant: ["l5", "j5"]),
        .init(text: "practice question", kind: "note", relevant: ["j3"]),
        .init(text: "import time vs run time", kind: "note", relevant: ["p4"]),
        .init(text: "scraper", kind: "note", relevant: ["p10", "j4"]),
        // paraphrase
        .init(text: "why the call stack overflows without a stopping condition", kind: "paraphrase", relevant: ["a1"]),
        .init(text: "caching results of repeated subcalls", kind: "paraphrase", relevant: ["a10", "j1"]),
        .init(text: "parallelism limits in CPython", kind: "paraphrase", relevant: ["p7", "p9", "j4"]),
        .init(text: "losing data during leader failover", kind: "paraphrase", relevant: ["d4"]),
        .init(text: "ordering events across machines", kind: "paraphrase", relevant: ["d7", "d8", "j9"]),
        .init(text: "matrix that stretches without turning a vector", kind: "paraphrase", relevant: ["l1"]),
        .init(text: "agreement impossible with crashes", kind: "paraphrase", relevant: ["d2"]),
        .init(text: "shared mutable default parameter", kind: "paraphrase", relevant: ["p10", "j10"]),
    ]

    struct Score { var recall = 0.0, mrr = 0.0, n = 0 }

    @Test func contextualSearchFindsMarksByPlaceWithoutLosingWords() async throws {
        let store = BindMetadataStore(inMemory: true)
        var sourceIDs: [String: UUID] = [:]
        var keyOf: [UUID: String] = [:]
        for (offset, mark) in Self.marks.enumerated() {
            let sourceID: UUID
            if let id = sourceIDs[mark.source] { sourceID = id } else {
                sourceID = UUID(); sourceIDs[mark.source] = sourceID
                try await store.insertTestSource(id: sourceID, name: mark.source)
            }
            var selectors: [AnchorSelector] = [.textQuote(exact: mark.quote, prefix: mark.prefix, suffix: mark.suffix), .textPosition(start: offset * 200, end: offset * 200 + mark.quote.utf16.count)]
            if !mark.headings.isEmpty { selectors.append(.headingPath(mark.headings)) }
            let record = try await store.addMark(MarkRecord(sourceID: sourceID, anchor: Anchor(sourceID: sourceID, selectors: selectors), quote: mark.quote,
                                                            intent: .revisit, noteText: mark.note, section: mark.section))
            keyOf[record.id] = mark.key
        }

        let configs: [(name: String, contextual: Bool, matching: MarkSearchMatching)] = [
            ("plain, all words", false, .allWords), ("plain, any word", false, .anyWord),
            ("context, all words", true, .allWords), ("context, any word", true, .anyWord),
        ]
        var table: [String: [String: Score]] = [:]
        for config in configs {
            for query in Self.queries {
                let hits = try await store.searchMarks(query.text, sourceID: nil, statuses: [.active], matching: config.matching,
                                                       contextual: config.contextual, limit: 5).compactMap { keyOf[$0.id] }
                let found = Set(hits).intersection(query.relevant).count
                let recall = Double(found) / Double(min(query.relevant.count, 5))
                let rank = hits.firstIndex(where: query.relevant.contains).map { 1.0 / Double($0 + 1) } ?? 0
                for kind in [query.kind, "all"] {
                    var score = table[config.name, default: [:]][kind, default: Score()]
                    score.recall += recall; score.mrr += rank; score.n += 1
                    table[config.name, default: [:]][kind] = score
                }
            }
        }

        let kinds = ["words", "place", "note", "paraphrase", "all"]
        var report = "\nMark retrieval (recall@5 / MRR), \(Self.marks.count) marks, \(Self.queries.count) queries\n"
        report += "config".padding(toLength: 20, withPad: " ", startingAt: 0) + kinds.map { $0.padding(toLength: 14, withPad: " ", startingAt: 0) }.joined() + "\n"
        for config in configs {
            report += config.name.padding(toLength: 20, withPad: " ", startingAt: 0)
            for kind in kinds {
                let s = table[config.name]![kind]!
                report += String(format: "%.2f / %.2f   ", s.recall / Double(s.n), s.mrr / Double(s.n))
            }
            report += "\n"
        }
        print(report)
        try? report.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("bind-mark-retrieval.txt"), atomically: true, encoding: .utf8)

        func recall(_ config: String, _ kind: String) -> Double { table[config]![kind]!.recall / Double(table[config]![kind]!.n) }
        // What Q7's decision rests on: context helps place queries and costs nothing on word and note queries.
        #expect(recall("context, any word", "place") > recall("plain, any word", "place"))
        #expect(recall("context, any word", "words") >= recall("plain, any word", "words"))
        #expect(recall("context, any word", "note") >= recall("plain, any word", "note"))
        // The agent's default is any-word: questions have words the marks don't.
        #expect(recall("context, any word", "all") >= recall("context, all words", "all"))
    }
}
