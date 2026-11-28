import AppKit
import SwiftUI

/// History drawer listing past conversations with date grouping, renaming, and deletion.
public struct ChatHistoryDrawer: View {
    public let chatVM: ChatViewModel

    @State private var hoveredSessionId: UUID?
    @State private var pendingDelete: ConversationMeta?
    @State private var pendingRename: ConversationMeta?
    @State private var renameDraft = ""

    public init(chatVM: ChatViewModel) {
        self.chatVM = chatVM
    }

    public var body: some View {
        VStack(spacing: 0) {
            if chatVM.sessionList.isEmpty {
                emptyState
            } else {
                sessionList
            }
        }
        .onAppear {
            Task { await chatVM.loadSessionList() }
        }
        .alert("Rename Chat", isPresented: Binding(
            get: { pendingRename != nil },
            set: { if !$0 { pendingRename = nil } }
        )) {
            TextField("Chat title", text: $renameDraft)
            Button("Cancel", role: .cancel) { pendingRename = nil }
            Button("Rename") {
                if let session = pendingRename {
                    chatVM.renameSession(session.id, to: renameDraft)
                }
                pendingRename = nil
            }
            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            "Delete this conversation?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { session in
            Button("Delete", role: .destructive) {
                chatVM.deleteSessionFromList(session.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text("“\(session.title.isEmpty ? "New Chat" : session.title)” will be permanently deleted.")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No conversations yet")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text("Start a new chat to see it here.")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var sessionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2, pinnedViews: []) {
                ForEach(groupedSessions, id: \.title) { group in
                    Section {
                        ForEach(group.sessions) { session in
                            sessionRow(session)
                        }
                    } header: {
                        Text(group.title)
                            .font(BindStyle.Font.sectionHeader)
                            .foregroundStyle(.secondary)
                            .tracking(BindStyle.Font.sectionHeaderTracking)
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                            .padding(.bottom, 4)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
        }
    }

    private func sessionRow(_ session: ConversationMeta) -> some View {
        let isSelected = session.id == chatVM.sessionId
        let isHovered = hoveredSessionId == session.id
        let subtitle = (session.snippet?.isEmpty == false) ? session.snippet! : relativeDate(session.updatedAt)

        return Button {
            chatVM.loadSession(session.id)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title.isEmpty ? "New Chat" : session.title)
                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isHovered {
                    Menu {
                        Button {
                            renameDraft = session.title
                            pendingRename = session
                        } label: {
                            Label("Rename…", systemImage: "pencil")
                        }

                        Button {
                            let url = chatVM.store.fileURL(for: session.id)
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }

                        Divider()

                        Button(role: .destructive) {
                            pendingDelete = session
                        } label: {
                            Label("Delete Conversation", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? BindStyle.Color.rowSelected : (isHovered ? BindStyle.Color.hover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { h in
            hoveredSessionId = h ? session.id : nil
        }
    }

    // MARK: - Date Grouping

    private struct SessionGroup {
        let title: String
        let sessions: [ConversationMeta]
    }

    private var groupedSessions: [SessionGroup] {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)

        var buckets: [(rank: Int, title: String, sessions: [ConversationMeta])] = []

        func appendSession(_ session: ConversationMeta, rank: Int, title: String) {
            if let idx = buckets.firstIndex(where: { $0.rank == rank }) {
                buckets[idx].sessions.append(session)
            } else {
                buckets.append((rank, title, [session]))
            }
        }

        let sorted = chatVM.sessionList.sorted { $0.updatedAt > $1.updatedAt }

        for session in sorted {
            let dayStart = calendar.startOfDay(for: session.updatedAt)
            let daysAgo = calendar.dateComponents([.day], from: dayStart, to: startOfToday).day ?? 0

            if daysAgo <= 0 {
                appendSession(session, rank: 0, title: "Today")
            } else if daysAgo == 1 {
                appendSession(session, rank: 1, title: "Yesterday")
            } else if daysAgo <= 7 {
                appendSession(session, rank: 2, title: "Previous 7 Days")
            } else {
                appendSession(session, rank: 3, title: "Older")
            }
        }

        return buckets.sorted { $0.rank < $1.rank }.map {
            SessionGroup(title: $0.title, sessions: $0.sessions)
        }
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
