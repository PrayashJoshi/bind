import Foundation
import Observation

/// How each indexed PDF's text stands, held in memory for rows, cards, menus and the Info tab, so none of them
/// queries the index. Loaded once, then kept current from `IndexDatabase.pageTextChanges()`.
@MainActor
@Observable
final class PDFTextStates {
    static let shared = PDFTextStates()

    /// Every indexed PDF. The Info tab reads this; it changes with each recognized page during a run.
    private(set) var statuses: [UUID: PDFTextStatus] = [:]
    /// Rows and menus read these three, which change only when a book starts or finishes.
    private(set) var recognized: Set<UUID> = []
    private(set) var needing: Set<UUID> = []
    private(set) var running: Set<UUID> = []

    private init() {
        let indexing = IndexingService.shared
        Task { [weak self] in
            let changes = indexing.database.pageTextChanges()      // subscribed before the first read, so nothing is missed
            for (id, status) in (try? await indexing.database.textStatuses()) ?? [:] { self?.set(status, for: id) }
            for await id in changes { self?.set(await indexing.textStatus(id), for: id) }
        }
    }

    private func set(_ status: PDFTextStatus?, for id: UUID) {
        if statuses[id] != status { statuses[id] = status }
        update(\.recognized, id, status?.isRecognized == true)
        update(\.needing, id, (status?.failing ?? 0) > 0)
        update(\.running, id, status?.run != nil)
    }

    private func update(_ set: ReferenceWritableKeyPath<PDFTextStates, Set<UUID>>, _ id: UUID, _ member: Bool) {
        guard self[keyPath: set].contains(id) != member else { return }
        if member { self[keyPath: set].insert(id) } else { self[keyPath: set].remove(id) }
    }

    /// "Recognize Text": OCR this book's failing pages now, starting near the page last read.
    func recognize(_ id: UUID) {
        let open = LinkNavigator.shared.layout?.tabs.first { $0.sourceID == id }
        let live = open.flatMap { SurfaceStore.shared.pdfPlace(tabID: $0.id) }
        Task {
            var page = live.map { $0.page - 1 }
            if page == nil, case .pdf(let index, _, _)? = try? await BindMetadataStore.shared.readingPosition(sourceID: id) { page = index }
            await IndexingService.shared.recognizeText(id, around: page ?? 0)
        }
    }
}
