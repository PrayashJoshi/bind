import AppKit
import SwiftUI
import UniformTypeIdentifiers
import BindMarkdownUI

/// Primary AI chat panel hosted in `RightPane`.
public struct AIChatView: View {
    @Bindable public var chatVM: ChatViewModel
    @State private var composerHeight: CGFloat = ChatInputTextView.minContentHeight
    @State private var focusRef = ChatInputTextView.FocusRef()

    public init(chatVM: ChatViewModel) {
        self.chatVM = chatVM
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header toolbar (shared BindToolbar, draws its own hairline)
            headerStrip

            // Content: Chat or History Drawer (cross-fade)
            ZStack {
                if chatVM.showHistory {
                    ChatHistoryDrawer(chatVM: chatVM)
                        .transition(.opacity)
                } else {
                    chatMainContent
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .top) {
                if let message = chatVM.copyFeedbackMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                        Text(message)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(BindStyle.Color.toolbar)
                    )
                    .overlay(
                        Capsule().stroke(BindStyle.Color.hairline, lineWidth: 1)
                    )
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(BindStyle.Motion.fast, value: chatVM.copyFeedbackMessage)
        }
        .background(BindStyle.Color.pane)
        .animation(BindStyle.Motion.fade, value: chatVM.showHistory)
        .task {
            await chatVM.bootstrap()
        }
        .onAppear {
            // A tab switch can remount the chat. Only an idle keyboard comes here.
            if NSApp.keyWindow?.firstResponder is NSWindow { focusRef.focus() }
        }
        .onChange(of: chatVM.composerWantsFocus) { _, wanted in
            guard wanted else { return }
            chatVM.composerWantsFocus = false
            focusRef.focus()
        }
        .onDrop(of: [UTType.image, UTType.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
    }

    // MARK: - Header Strip

    private var headerStrip: some View {
        BindToolbar {
            ToolbarIconButton(
                systemImage: chatVM.showHistory ? "xmark" : "clock.arrow.circlepath",
                label: chatVM.showHistory ? "Back to Chat" : "Conversation History"
            ) {
                chatVM.showHistory.toggle()
                if chatVM.showHistory {
                    Task { await chatVM.loadSessionList() }
                }
            }

            // Title menu. The native indicator is hidden so the single chevron below is the only one.
            Menu {
                Button {
                    chatVM.copyChatLog()
                } label: {
                    Label("Copy Chat Log", systemImage: "doc.on.doc")
                }

                Button {
                    chatVM.copyRawJSONL()
                } label: {
                    Label("Copy Raw JSONL", systemImage: "curlybraces")
                }

                Divider()

                Button("Export Chat Log...") {}
                    .disabled(true)

                Button("Archive Chat") {}
                    .disabled(true)

                Button("Delete Chat", role: .destructive) {}
                    .disabled(true)
            } label: {
                HStack(spacing: 4) {
                    Text(chatVM.sessionTitle ?? "New Chat")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)

            Spacer(minLength: 0)

            // Provider / Model pill
            Button {
                chatVM.layoutState?.openSettingsTab(category: .aiModels)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 10))
                    Text(providerModelLabel)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .frame(height: BindStyle.Size.toolbarControl)
                .background(Capsule().fill(BindStyle.Color.pressed))
                .overlay(Capsule().stroke(BindStyle.Color.hairline, lineWidth: BindStyle.Size.hairline))
            }
            .buttonStyle(.plain)
            .help("Configure AI Provider & Model")

            ToolbarIconButton(systemImage: "square.and.pencil", label: "New Conversation") {
                chatVM.newSession()
                focusRef.focus()
            }
        }
    }

    /// The model the next message goes to.
    private var providerModelLabel: String {
        let ref = chatVM.catalog.chatModels().primary
        if let model = chatVM.catalog.modelInfo(providerId: ref.providerId, modelId: ref.model) {
            return model.name
        }
        return ref.model.isEmpty ? ref.providerId : ref.model
    }

    // MARK: - Main Chat Content

    private var chatMainContent: some View {
        VStack(spacing: 0) {
            ChatTranscript(chatVM: chatVM)

            // Error banner if any
            if let error = chatVM.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .font(.system(size: 12))
                    Text(error)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
            }

            // Attachment strip (if pending attachments exist)
            if !chatVM.pendingAttachments.isEmpty {
                AttachmentPreviewStrip(
                    attachments: chatVM.pendingAttachments,
                    onRemove: { chatVM.removeAttachment($0) }
                )
            }

            // Composer area
            composerArea
        }
    }

    // MARK: - Composer Area

    private var composerArea: some View {
        VStack(spacing: 0) {
            ChatQueuedMessages(chatVM: chatVM)
                .padding(.horizontal, 16)

            HStack(alignment: .bottom, spacing: 8) {
                // Attach button
                Button {
                    presentAttachmentPicker()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Attach Image")

                // Text input
                ChatInputTextView(
                    text: $chatVM.inputText,
                    placeholder: "Ask anything...",
                    contentHeight: $composerHeight,
                    resetToken: chatVM.inputResetToken,
                    focusRef: focusRef,
                    onSend: {
                        chatVM.sendMessage()
                    },
                    onPasteImage: { data in
                        chatVM.addImageAttachment(imageData: data)
                    }
                )
                .frame(height: composerHeight)

                // Send or Stop button
                if chatVM.isStreaming {
                    Button {
                        chatVM.cancelStream()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Stop generating")
                } else {
                    Button {
                        chatVM.sendMessage()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Send message (Return)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .fill(BindStyle.Color.pane)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .stroke(BindStyle.Color.hairline, lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                focusRef.focus()
            }
            .modifier(ChatContextPeek(chatVM: chatVM))
            .padding(.horizontal, 12)
            .padding(.top, 4)

            ChatContextMeter(chatVM: chatVM)
                .padding(.horizontal, 18)
                .padding(.bottom, 4)
        }
    }

    private var canSend: Bool {
        !chatVM.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chatVM.pendingAttachments.isEmpty
    }

    private func presentAttachmentPicker() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .png, .jpeg]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            for url in panel.urls {
                if let data = try? Data(contentsOf: url) {
                    chatVM.addImageAttachment(imageData: data, label: url.lastPathComponent)
                }
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    let ext = url.pathExtension.lowercased()
                    if ["png", "jpg", "jpeg", "gif", "bmp", "tiff", "webp"].contains(ext),
                       let img = NSImage(contentsOf: url),
                       let data = img.pngData() {
                        DispatchQueue.main.async {
                            chatVM.addImageAttachment(imageData: data, label: url.lastPathComponent)
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                handled = true
                _ = provider.loadObject(ofClass: NSImage.self) { img, _ in
                    guard let img = img as? NSImage, let data = img.pngData() else { return }
                    DispatchQueue.main.async {
                        chatVM.addImageAttachment(imageData: data, label: "Dropped Image")
                    }
                }
            }
        }
        return handled
    }
}

/// The conversation. Its own view so a streamed token redraws this and not the header or composer.
private struct ChatTranscript: View {
    let chatVM: ChatViewModel

    var body: some View {
        if chatVM.turns.isEmpty {
            emptyStateView
        } else {
            messageScrollView
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()

            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)

            Text("Ask anything")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.secondary)

            Text("Ask questions, read documents, write notes, or solve math with LaTeX.")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Message Scroll View

    private var messageScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    let items = ChatDisplayItem.build(from: chatVM.turns, isStreaming: chatVM.isStreaming)
                    ForEach(items) { item in
                        displayRow(item)
                            .id(item.id)
                    }

                    // Bottom anchor for smooth auto-scrolling
                    Color.clear
                        .frame(height: 1)
                        .id("bottomAnchor")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            }
            .onChange(of: chatVM.turns.count) { _, _ in
                withAnimation(BindStyle.Motion.fast) {
                    proxy.scrollTo("bottomAnchor", anchor: .bottom)
                }
            }
            .onChange(of: chatVM.turns.last?.content) { _, _ in
                proxy.scrollTo("bottomAnchor", anchor: .bottom)
            }
            .onChange(of: chatVM.turns.last?.thinking) { _, _ in
                proxy.scrollTo("bottomAnchor", anchor: .bottom)
            }
            .onChange(of: chatVM.isStreaming) { _, streaming in
                if streaming {
                    withAnimation(BindStyle.Motion.fast) {
                        proxy.scrollTo("bottomAnchor", anchor: .bottom)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func displayRow(_ item: ChatDisplayItem) -> some View {
        switch item {
        case .turn(let turn):
            ChatBubbleView(
                turn: turn,
                resolveCitation: { chatVM.resolveCitation($0) },
                onOpenCitation: { itemId, anchor in
                    chatVM.openCitation(itemId: itemId, anchor: anchor)
                },
                markdownTheme: .bind(),
                sourceTitle: { chatVM.sourceTitle(for: $0) }
            )
            .equatable()

        case .steps(_, let steps, let isLive):
            AgentStepsView(steps: steps, isLive: isLive, theme: .bind())

        case .notice(_, let text):
            Label(text, systemImage: "arrow.triangle.branch")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
