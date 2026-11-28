//
//  MainColumn.swift
//  Bind
//
//  Main content column with internal document toolbar.
//

import SwiftUI
import UniformTypeIdentifiers

struct MainColumn: View {
    @Bindable var layout: LayoutState
    @State private var isInboxTargeted = false

    var body: some View {
        Group {
            if layout.tabs.isEmpty || layout.activeSurface == .projectFolder || layout.activeTab?.documentKind == .library {
                ProjectFolderHomeView(layout: layout, location: layout.selectedStorageLocation)
            } else if layout.activeTab?.documentKind == .settings {
                SettingsView(layout: layout)
            } else if layout.activeTab?.documentKind == .home {
                BindStyle.Color.pane
            } else {
                VStack(spacing: 0) {
                    // Document toolbar
                    BindToolbar {
                        HistoryButtons(layout: layout)
                        if layout.activeTab?.documentKind == .markdown {
                            MarkdownWidthButton(layout: layout)
                            DocumentLockButton(layout: layout)
                        }
                        Spacer()
                        LoadingIndicator(isActive: layout.isLoadingPage)
                    }

                    // Content area
                    ZStack {
                        BindStyle.Color.pane

                        if let tab = layout.activeTab {
                            DocumentSessionContent(session: layout.sessions.session(for: tab.sourceID), tab: tab, surfaces: layout.surfaces)
                                .id(tab.id)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .opacity(isInboxTargeted ? 0.45 : 1)
        .overlay {
            if isInboxTargeted {
                Label("Drop in Inbox", systemImage: "tray")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.primary)
                    .allowsHitTesting(false)
            }
        }
        .overlay { MarkPillOverlay(pill: layout.markPill, panel: layout.markPillPanel) }
        .onAppear { layout.connectMarkPill() }
        .onDrop(of: [.fileURL], isTargeted: $isInboxTargeted) { providers in
            LibraryImporter.handleDrop(providers) { layout.revealItemID = $0.first?.id }
        }
    }
}

/// A tab's session: conflict banner plus the kind's surface, or a status line while loading / failed.
struct DocumentSessionContent: View {
    let session: DocumentSession?
    let tab: TabModel
    let surfaces: SurfaceStore

    var body: some View {
        if let session {
            VStack(spacing: 0) {
                if session.conflict != nil { ConflictBanner(session: session) }
                switch session.state {
                case .loading:
                    Color.clear     // the toolbar shows the spinner, so a quick load doesn't flash
                case .failed(let message):
                    VStack(spacing: 8) {
                        status(message)
                        if message == DocumentSession.cannotPreview, let url = session.fileURL {
                            Button("Open in default app") { NSWorkspace.shared.open(url) }
                        }
                    }
                case .ready:
                    SurfaceHost(surface: surfaces.surface(for: tab.id, session: session))
                }
            }
        } else {
            status(tab.title)
        }
    }

    private func status(_ text: String) -> some View {
        Text(text).font(BindStyle.Font.tab).foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ConflictBanner: View {
    let session: DocumentSession

    var body: some View {
        HStack(spacing: 12) {
            Text("Changed on disk.").font(BindStyle.Font.tab)
            Button("Keep mine") { resolve(keepMine: true) }
            Button("Use disk version") { resolve(keepMine: false) }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.yellow.opacity(0.18))
    }

    private func resolve(keepMine: Bool) {
        Task { try? await session.resolveConflict(keepMine: keepMine) }
    }
}

/// Back and Forward through the tab's in-place link navigation.
private struct HistoryButtons: View {
    let layout: LayoutState

    var body: some View {
        ToolbarIconButton(systemImage: "chevron.left", label: "Back") { layout.perform(.navigateBack) }
            .disabled(!layout.canGoBack)
            .opacity(layout.canGoBack ? 1 : 0.4)
        ToolbarIconButton(systemImage: "chevron.right", label: "Forward") { layout.perform(.navigateForward) }
            .disabled(!layout.canGoForward)
            .opacity(layout.canGoForward ? 1 : 0.4)
    }
}

/// Locks the note so it can't be changed through its session, or unlocks it. Hidden for a draft, which has no row yet.
private struct DocumentLockButton: View {
    let layout: LayoutState

    var body: some View {
        let session = layout.sessions.session(for: layout.activeTab?.sourceID)
        if let session, session.state == .ready {
            Button { layout.perform(.toggleDocumentLock) } label: {
                Image(systemName: session.isLocked ? "lock.fill" : "lock.open")
                    .foregroundStyle(session.isLocked ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help(session.isLocked ? "Unlock" : "Lock")
            .accessibilityLabel(session.isLocked ? "Unlock document" : "Lock document")
        }
    }
}

/// Reading column ⇄ full width for Markdown notes. One global setting, shared with ⌥⌘W.
private struct MarkdownWidthButton: View {
    let layout: LayoutState
    @AppStorage(MarkdownEditorHost.fullWidthKey) private var fullWidth = false

    var body: some View {
        Button { layout.perform(.toggleMarkdownWidth) } label: {
            Image(systemName: "arrow.left.and.right")
                .foregroundStyle(fullWidth ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .help(fullWidth ? "Use reading width" : "Use full width")
        .accessibilityLabel("Toggle full width")
    }
}
