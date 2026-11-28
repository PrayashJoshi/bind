import Foundation

/// The documents `read` and `search_document` can reach. A send starts from the snapshot its
/// prompt was built with, and this retakes it when the agent or the user changes tabs mid-run.
public actor WorkspaceTargets {
    public struct Targets: Sendable {
        public var active: DocumentToolTarget?
        public var all: [DocumentToolTarget]

        public init(active: DocumentToolTarget?, all: [DocumentToolTarget]) {
            self.active = active
            self.all = all
        }

        public init(snapshot: WorkspaceContextSnapshot) {
            all = snapshot.openTabs
                .filter { ![.home, .library, .settings].contains($0.kind) }
                .map { DocumentToolTarget(from: $0) }
            // Nil on Library or Settings: reading some other open tab would answer the wrong question.
            active = snapshot.activeDocument.map { document in
                DocumentToolTarget(from: document, tab: snapshot.openTabs.first { $0.id == document.itemId })
            }
        }
    }

    private weak var layout: LayoutState?
    private let documentCharBudget: Int
    private var targets: Targets
    private var tabsKey: [String]

    public init(snapshot: WorkspaceContextSnapshot, layout: LayoutState? = nil, documentCharBudget: Int = 24_000) {
        self.layout = layout
        self.documentCharBudget = documentCharBudget
        targets = Targets(snapshot: snapshot)
        tabsKey = snapshot.openTabs.map(\.id) + [snapshot.openTabs.first(where: \.isActive)?.id ?? ""]
    }

    public init(fixed targets: Targets) {
        documentCharBudget = 0
        self.targets = targets
        tabsKey = []
    }

    public func current() async -> Targets {
        guard let layout else { return targets }
        let live = await MainActor.run { layout.tabs.map(\.id.uuidString) + [layout.selectedTabID.uuidString] }
        if live != tabsKey {
            targets = Targets(snapshot: await LLMContextProvider.buildSnapshot(from: layout, documentCharBudget: documentCharBudget))
            tabsKey = live
        }
        return targets
    }
}
