import Foundation
@testable import Bind

/// Predetermined marks for tests and agent evals, added through the store's own `add`.
enum MarkFixtures {
    struct Document: Decodable {
        struct Mark: Decodable {
            let source: String
            let quote: String
            let intent: MarkIntent
            let author: MarkAuthor
            let note_text: String?
            let selectors: [AnchorSelector]
        }
        let note_text: String
        let marks: [Mark]
    }

    struct Loaded {
        let noteID: UUID
        let pdfID: UUID
        let noteText: String
        let marks: [MarkRecord]
    }

    static func load(into store: BindMetadataStore) async throws -> Loaded {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/marks.json")
        let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
        let noteID = UUID()
        let pdfID = UUID()
        try await store.insertTestSource(id: noteID, name: "Recursion")
        try await store.insertTestSource(id: pdfID, name: "Optimisation")
        var marks: [MarkRecord] = []
        for (offset, mark) in document.marks.enumerated() {
            let sourceID = mark.source == "pdf" ? pdfID : noteID
            marks.append(try await store.addMark(MarkRecord(
                sourceID: sourceID,
                anchor: Anchor(sourceID: sourceID, selectors: mark.selectors),
                quote: mark.quote,
                intent: mark.intent,
                author: mark.author,
                noteText: mark.note_text,
                createdAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(offset) * 60)
            )))
        }
        return Loaded(noteID: noteID, pdfID: pdfID, noteText: document.note_text, marks: marks)
    }
}
