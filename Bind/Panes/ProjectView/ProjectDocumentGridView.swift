//
//  ProjectDocumentGridView.swift
//  Bind
//
//  Adaptive grid presentation of document preview cards.
//  Consumes Phase 3 BindPreviewCardView. Double-clicking a card opens it in a tab.
//  Follows Bind's visual rules: restrained, quiet chrome, content-first.
//

import SwiftUI

// NOTE: Future power-user database list mode:
// A tabular or compact list view presentation with columns for Name, Kind, Date Modified,
// File Size, and custom tags/properties can be toggled here alongside this grid mode.

public struct ProjectDocumentGridView: View {
    public let documents: [BindStorageItem]
    public var selectedDocID: String?
    public let onSelectDocument: (BindStorageItem) -> Void
    public let onOpenDocument: (BindStorageItem) -> Void
    public var onDeleteDocument: ((BindStorageItem) -> Void)? = nil
    public var onRestoreDocument: ((BindStorageItem) -> Void)? = nil
    /// Gallery only: how many notes use each image, what dragging one writes, and "Reveal in sidebar".
    public var usedIn: ((BindStorageItem) -> Int)? = nil
    public var dragText: ((BindStorageItem) -> String)? = nil
    public var onReveal: ((BindStorageItem) -> Void)? = nil

    private let columns = [
        GridItem(.adaptive(minimum: 200, maximum: 240), spacing: 16)
    ]

    public init(
        documents: [BindStorageItem],
        selectedDocID: String? = nil,
        onSelectDocument: @escaping (BindStorageItem) -> Void,
        onOpenDocument: @escaping (BindStorageItem) -> Void,
        onDeleteDocument: ((BindStorageItem) -> Void)? = nil,
        onRestoreDocument: ((BindStorageItem) -> Void)? = nil,
        usedIn: ((BindStorageItem) -> Int)? = nil,
        dragText: ((BindStorageItem) -> String)? = nil,
        onReveal: ((BindStorageItem) -> Void)? = nil
    ) {
        self.documents = documents
        self.selectedDocID = selectedDocID
        self.onSelectDocument = onSelectDocument
        self.onOpenDocument = onOpenDocument
        self.onDeleteDocument = onDeleteDocument
        self.onRestoreDocument = onRestoreDocument
        self.usedIn = usedIn
        self.dragText = dragText
        self.onReveal = onReveal
    }

    /// Dragging a card writes text (an embed) only where the page gives some.
    @ViewBuilder
    private func draggable(_ card: some View, _ doc: BindStorageItem) -> some View {
        if let dragText {
            card.onDrag { NSItemProvider(object: dragText(doc) as NSString) }
        } else {
            card
        }
    }

    public var body: some View {
        LazyVGrid(columns: columns, spacing: 16) {
            ForEach(documents) { doc in
                draggable(BindPreviewCardView(
                    item: doc,
                    cardSize: BindPreviewCardView.gridCardSize,
                    isSelected: selectedDocID == doc.id,
                    usedInCount: usedIn?(doc),
                    onSelect: {
                        onSelectDocument(doc)
                    },
                    onOpen: {
                        onOpenDocument(doc)
                    }
                ), doc)
                .contextMenu {
                    Button {
                        onOpenDocument(doc)
                    } label: {
                        Label("Open in Tab", systemImage: "doc.text")
                    }
                    if doc.kind == .pdf { RecognizeTextMenuItem(sourceID: doc.sourceID) }

                    if let onReveal {
                        Button {
                            onReveal(doc)
                        } label: {
                            Label("Reveal in Sidebar", systemImage: "sidebar.left")
                        }
                    }

                    if let onRestoreDocument {
                        Button {
                            onRestoreDocument(doc)
                        } label: {
                            Label("Put Back", systemImage: "arrow.uturn.backward")
                        }
                    }

                    if let onDeleteDocument {
                        Divider()
                        Button(role: .destructive) {
                            onDeleteDocument(doc)
                        } label: {
                            Label(onRestoreDocument != nil ? "Delete Permanently" : "Move to Trash", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .onKeyPress(.return) {
            if let selected = documents.first(where: { $0.id == selectedDocID }) {
                onOpenDocument(selected)
                return .handled
            }
            return .ignored
        }
    }
}
