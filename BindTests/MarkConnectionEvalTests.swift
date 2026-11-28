import Foundation
import Testing
@testable import Bind

/// Q2's eval: are connections kept as note paragraphs that attach two marks (co-attachment, built) enough, or does the
/// agent need a typed relation table (`mark_relation(a, b, kind, rationale)`, not built)?
///
/// Deterministic, with no model: each representation answers from what its tool would hand the agent. Co-attachment
/// answers from `open_marks`' real output (the paragraph text and the handles it also attaches); a relation's kind
/// counts as recovered only if the paragraph names it (a small word list, standing in for the agent reading it).
/// The typed table answers exactly, by construction. Half the paragraphs name their relation and half don't, as an
/// agent's writing would vary. What this can't show: whether a model reads an implicit paragraph's relation right, or
/// labels a typed edge right when writing it; that needs a model in the loop (Group 5).
@MainActor
struct MarkConnectionEvalTests {
    enum Kind: String, CaseIterable { case contradicts, supports, elaborates, sameIdea = "same idea" }

    static let marks: [(key: String, file: String, quote: String)] = [
        ("a1", "Algorithms.pdf", "Recursion is always slower than iteration."),
        ("a2", "Algorithms.pdf", "A recursive method must have a base case."),
        ("a3", "Algorithms.pdf", "Memoization turns exponential recursion into linear time."),
        ("a4", "Algorithms.pdf", "Divide and conquer splits a problem into halves."),
        ("p1", "Performance.pdf", "In our benchmarks, tail-recursive code ran as fast as loops."),
        ("p2", "Performance.pdf", "Function call overhead dominated the small inputs."),
        ("p3", "Performance.pdf", "Caching results cut the Fibonacci runtime from minutes to milliseconds."),
        ("p4", "Performance.pdf", "Merge sort's recursion depth grows with log n."),
        ("n1", "Recursion notes", "Every recursion needs a stopping condition."),
        ("n2", "Recursion notes", "Deep recursion can overflow the stack."),
        ("n3", "Recursion notes", "Quicksort partitions around a pivot."),
        ("n4", "Recursion notes", "Iteration avoids stack frames entirely."),
    ]

    /// The ground truth. `explicit`: the paragraph names its relation.
    static let connections: [(kind: Kind, a: String, b: String, paragraph: String, explicit: Bool)] = [
        (.contradicts, "a1", "p1", "The benchmark contradicts the claim that recursion is always slower: tail calls ran as fast as loops.", true),
        (.supports, "a1", "p2", "Call overhead is the reason recursion lost on the small inputs.", false),
        (.supports, "a3", "p3", "The Fibonacci timings support memoization: caching cut minutes to milliseconds.", true),
        (.sameIdea, "a2", "n1", "Same idea in both: a base case is the stopping condition.", true),
        (.elaborates, "a4", "p4", "The merge sort figure elaborates on divide and conquer: halving gives log n depth.", true),
        (.contradicts, "n4", "p1", "Loops avoid frames; the tail-recursive runs matched them anyway.", false),
        (.elaborates, "n2", "a2", "Without the base case the calls pile up until the stack runs out.", false),
        (.sameIdea, "n3", "a4", "Quicksort is divide and conquer with a pivot instead of halves.", false),
    ]

    /// Words that name each relation, standing in for the agent reading a paragraph.
    static let lexicon: [Kind: [String]] = [
        .contradicts: ["contradict", "disagree", "oppose", "refute", "conflicts with"],
        .supports: ["support", "confirm", "evidence for", "backs"],
        .elaborates: ["elaborate", "expands on", "in detail"],
        .sameIdea: ["same idea", "restate", "says the same"],
    ]

    struct Score { var hit = 0.0, n = 0.0; var value: Double { n == 0 ? 0 : hit / n } }

    @Test func coAttachmentFindsEveryConnectionButOnlyNamedKinds() async throws {
        let store = BindMetadataStore(inMemory: true), session = UUID()
        var files: [String: UUID] = [:], names: [UUID: String] = [:], ids: [String: UUID] = [:]
        for file in Set(Self.marks.map(\.file)).union(["Connections"]) {
            let id = UUID(); files[file] = id; names[id] = file
            try await store.insertTestSource(id: id, name: file)
        }
        for mark in Self.marks {
            let source = files[mark.file]!
            ids[mark.key] = try await store.addMark(MarkRecord(sourceID: source, anchor: Anchor(sourceID: source, selectors: [
                .textQuote(exact: mark.quote, prefix: "", suffix: "")]), quote: mark.quote, intent: .revisit)).id
        }
        // Co-attachment: one agent note, one paragraph per connection, attaching both marks.
        var offset = 0
        for connection in Self.connections {
            let anchor = Anchor(sourceID: files["Connections"]!, selectors: [.textQuote(exact: connection.paragraph, prefix: "", suffix: ""),
                                                                              .textPosition(start: offset, end: offset + connection.paragraph.utf16.count)])
            for key in [connection.a, connection.b] {
                _ = try await store.addAttachment(MarkAttachmentRecord(markID: ids[key]!, noteSourceID: files["Connections"]!, anchor: anchor, author: .agent))
            }
            offset += connection.paragraph.utf16.count + 2
        }
        let keyOf = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) }), fileNames = names
        for key in ids.keys.sorted() { _ = MarkHandles.shared.handle(ids[key]!, session: session) }
        let open = OpenMarksTool(store: store, names: { fileNames[$0] ?? "?" })

        /// What co-attachment tells the agent about one mark: each neighbour with the paragraph that links them.
        func coAttached(_ key: String) async throws -> (neighbours: [(key: String, paragraph: String)], characters: Int) {
            let handle = MarkHandles.shared.handle(ids[key]!, session: session)
            let out = try await open.execute(input: ["handles": .string(handle)], context: ToolExecutionContext(sessionId: session)).content
            var found: [(String, String)] = [], paragraph = ""
            for line in out.components(separatedBy: "\n") {
                if line.hasPrefix("- Connections: \"") { paragraph = String(line.dropFirst(16).dropLast()) }
                guard line.hasPrefix("  also attaches: ") else { continue }
                for match in line.matches(of: /m\d+ \(/) {
                    let h = String(line[match.range].dropLast(2))
                    if let id = MarkHandles.shared.markID(h, session: session), let k = keyOf[id] { found.append((k, paragraph)) }
                }
            }
            return (found, out.count)
        }

        func truth(_ key: String) -> [(key: String, kind: Kind, paragraph: String, explicit: Bool)] {
            Self.connections.compactMap { c in
                c.a == key ? (c.b, c.kind, c.paragraph, c.explicit) : c.b == key ? (c.a, c.kind, c.paragraph, c.explicit) : nil
            }
        }

        var neighbours = (co: Score(), typed: Score()), kinds = (explicit: Score(), implicit: Score(), typed: Score())
        var falseKinds = 0, characters = (co: 0, typed: 0), questions = 0
        for mark in Self.marks where !truth(mark.key).isEmpty {
            let expected = truth(mark.key)
            let (got, size) = try await coAttached(mark.key)
            questions += 1
            characters.co += size
            // The typed table's answer: one line per edge, "mK (kind): rationale", plus the same header.
            characters.typed += expected.map { "\($0.key) (\($0.kind.rawValue)): \($0.paragraph)\n".count }.reduce(40, +)
            // "What connects to this mark?"
            neighbours.co.hit += Double(Set(got.map(\.key)).intersection(expected.map(\.key)).count)
            neighbours.co.n += Double(expected.count)
            neighbours.typed.hit += Double(expected.count); neighbours.typed.n += Double(expected.count)
            // "What contradicts / supports / … this mark?": a neighbour counts if its paragraph names the kind.
            for edge in expected {
                let paragraph = got.first { $0.key == edge.key }?.paragraph.lowercased() ?? ""
                let named = Self.lexicon[edge.kind]!.contains { paragraph.contains($0) }
                if edge.explicit { kinds.explicit.n += 1; kinds.explicit.hit += named ? 1 : 0 }
                else { kinds.implicit.n += 1; kinds.implicit.hit += named ? 1 : 0 }
                kinds.typed.n += 1; kinds.typed.hit += 1
                falseKinds += Kind.allCases.filter { $0 != edge.kind && Self.lexicon[$0]!.contains { paragraph.contains($0) } }.count
            }
        }

        let report = """

            Q2 eval: \(Self.marks.count) marks, \(Self.connections.count) connections (\(Self.connections.filter(\.explicit).count) paragraphs name their relation), \(questions) marks asked about
            question                               co-attachment   typed table
            what connects to this mark (recall)    \(String(format: "%.2f", neighbours.co.value))            \(String(format: "%.2f", neighbours.typed.value))
            what <kind> this mark, named           \(String(format: "%.2f", kinds.explicit.value))            \(String(format: "%.2f", kinds.typed.value))
            what <kind> this mark, not named       \(String(format: "%.2f", kinds.implicit.value))            \(String(format: "%.2f", kinds.typed.value))
            kinds wrongly read from a paragraph    \(falseKinds)               0
            why are they connected                 paragraph text  rationale column
            characters handed to the agent / mark  \(characters.co / questions)             \(characters.typed / questions)
            """
        print(report)
        try? report.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("bind-q2-eval.txt"), atomically: true, encoding: .utf8)

        // What the decision rests on.
        #expect(neighbours.co.value == 1, "co-attachment finds every connection, as the table does")
        #expect(kinds.explicit.value == 1, "a paragraph that names its relation gives the kind")
        #expect(kinds.implicit.value < 1, "one that doesn't, doesn't: the agent must name it, or a table must")
        #expect(falseKinds == 0)
    }
}
