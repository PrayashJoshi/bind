import AppKit
import BindMarkdownUI
import SwiftUI

// MARK: - Tool step

/// One tool step in the popup's short list. The words are the chat's own (`ToolActivity`).
nonisolated public struct PetToolStepItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public var title: String
    public var status: ToolUseStatus
    public var isError: Bool

    public init(id: String, name: String, title: String, status: ToolUseStatus, isError: Bool = false) {
        self.id = id
        self.name = name
        self.title = title
        self.status = status
        self.isError = isError
    }

    public init(record: ToolUseRecord) {
        self.id = record.id
        self.name = record.name
        self.title = ToolActivity.title(record)
        self.status = record.status
        self.isError = record.isError
    }
}

// MARK: - Placement

/// Where the pet and its popup go inside the window's play area: both stay fully inside it, the popup above the pet
/// when there is room and below when there isn't, its tail pointing at the pet.
nonisolated public struct PetBubbleLayout: Equatable, Sendable {
    public enum VerticalPlacement: Equatable, Sendable {
        case abovePet
        case belowPet
    }

    public let petFrame: NSRect
    public let bubbleFrame: NSRect
    public let placement: VerticalPlacement
    /// The tail's centre across the popup, from the popup's left edge.
    public let tailCenterX: CGFloat

    public static let maxBubbleWidth: CGFloat = PetBubbleSizing.wideWidth + 20
    public static let minBubbleWidth: CGFloat = PetBubbleSizing.compactWidth
    public static let verticalGap: CGFloat = 2
    public static let windowEdgeInset: CGFloat = 8
    public static let defaultTopChromeInset: CGFloat = 8

    public static func resolve(
        parentFrame: NSRect,
        proposedPetOrigin: NSPoint,
        petSize: NSSize,
        bubbleSize: NSSize,
        topChromeInset: CGFloat = Self.defaultTopChromeInset,
        edgeInset: CGFloat = Self.windowEdgeInset
    ) -> PetBubbleLayout {
        let safeMinX = parentFrame.minX + edgeInset
        let safeMinY = parentFrame.minY + edgeInset
        let safeMaxX = max(safeMinX + petSize.width, parentFrame.maxX - edgeInset)
        let safeMaxY = max(safeMinY + petSize.height, parentFrame.maxY - topChromeInset)
        let safeWidth = max(1, safeMaxX - safeMinX)
        let safeHeight = max(1, safeMaxY - safeMinY)

        // The pet, strictly inside.
        let petX = min(max(proposedPetOrigin.x, safeMinX), max(safeMinX, safeMaxX - petSize.width))
        let petY = min(max(proposedPetOrigin.y, safeMinY), max(safeMinY, safeMaxY - petSize.height))
        let petFrame = NSRect(x: round(petX), y: round(petY), width: petSize.width, height: petSize.height)

        // The popup keeps its size unless the column is smaller than it.
        let bWidth = min(max(bubbleSize.width, min(minBubbleWidth, safeWidth)), safeWidth)
        let bHeight = min(max(bubbleSize.height, 28), safeHeight)

        // Above the pet when it fits, below when it doesn't, else on the roomier side.
        let aboveY = petFrame.maxY + verticalGap
        let belowY = petFrame.minY - verticalGap - bHeight
        let placement: VerticalPlacement
        let rawY: CGFloat
        if aboveY + bHeight <= safeMaxY {
            placement = .abovePet
            rawY = aboveY
        } else if belowY >= safeMinY {
            placement = .belowPet
            rawY = belowY
        } else if safeMaxY - petFrame.maxY >= petFrame.minY - safeMinY {
            placement = .abovePet
            rawY = aboveY
        } else {
            placement = .belowPet
            rawY = belowY
        }
        let y = min(max(rawY, safeMinY), max(safeMinY, safeMaxY - bHeight))

        // Hangs from the pet's side of the column: trailing edge in the right half, leading edge in the left.
        let rawX = petFrame.midX >= parentFrame.midX ? petFrame.maxX - bWidth : petFrame.minX
        let x = min(max(rawX, safeMinX), max(safeMinX, safeMaxX - bWidth))
        let bubbleFrame = NSRect(x: round(x), y: round(y), width: round(bWidth), height: round(bHeight))

        let tailMargin: CGFloat = 28
        let tailX = min(max(petFrame.midX - bubbleFrame.minX, tailMargin), max(tailMargin, bubbleFrame.width - tailMargin))
        return PetBubbleLayout(petFrame: petFrame, bubbleFrame: bubbleFrame, placement: placement, tailCenterX: tailX)
    }
}

// MARK: - Panel

/// The popup's panel. Like the mark pill's, it takes the keyboard only when its field is clicked or asked for,
/// and it hands any Bind shortcut straight to the main window.
public final class AgentPetBubblePanel: NSPanel {
    var onShortcut: ((NSEvent) -> Bool)?
    var onCancel: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false                 // the card draws its own, so a changing size never re-computes a window shadow
        hidesOnDeactivate = true
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
        isExcludedFromWindowsMenu = true
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override public var canBecomeKey: Bool { true }
    override public var canBecomeMain: Bool { false }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || onShortcut?(event) == true
    }

    /// Esc, with nothing in the field to take it first: the popup goes away.
    override public func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// A click on a button works the first time, without first making the panel key.
final class PetBubbleHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Popup

/// Where the new words start when the popup steps to another question.
nonisolated private struct PetStepPose {
    var opacity = 1.0
    var x = 0.0
}

/// The popup: a header, then the question and what the agent is doing or said, then a field to answer in.
/// The reply is the chat's own `ChatBubbleView`, so markdown, citations and copy work as they do in the panel.
struct AgentPetBubbleContainerView: View {
    var controller: AgentPetController
    var chat: ChatViewModel
    @State private var focusRef = ChatInputTextView.FocusRef()
    @State private var composerHeight: CGFloat = 24
    @State private var replyHeight: CGFloat = 0
    @State private var highlighted: String?
    @Namespace private var thumb
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activity: AgentActivity { controller.activity }
    /// An earlier question and its answer, when the popup has been stepped back to one.
    private var past: PetExchange? {
        controller.reviewOffset > 0 ? PetExchange.at(back: controller.reviewOffset, in: chat.turns) : nil
    }
    private var shownQuestion: String? { past?.question ?? activity.question }
    private var shownReply: Turn? { past != nil ? past?.reply : activity.reply }

    var body: some View {
        VStack(spacing: 0) {
            if controller.placement == .belowPet { tail(pointingUp: true) }
            card
            if controller.placement == .abovePet { tail(pointingUp: false) }
        }
        .frame(width: controller.bubbleWidth)
        .padding(10)                                   // room for the shadow
        .fixedSize(horizontal: false, vertical: true)
        .animation(BindStyle.Motion.fast, value: controller.bubbleWidth)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { controller.bubbleContentResized($0) }
        // Held to the pet's side of the panel, so a lag in resizing it never shows as a gap by the pet.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: controller.placement == .abovePet ? .bottom : .top)
        .onChange(of: controller.focusReplyRequest) { _, _ in takeKeyboard() }
        .onAppear { if controller.focusPending { takeKeyboard() } }
    }

    private func takeKeyboard() {
        Task { @MainActor in
            focusRef.focus()
            controller.focusPending = false
        }
    }

    private var card: some View {
        VStack(spacing: 0) {
            header
            if hasBody { content }
            Rectangle().fill(BindStyle.Color.hairline).frame(height: BindStyle.Size.hairline)
            replyField
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(BindStyle.Color.hairline, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 8, y: 2)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 0) {
            headerButton("chats", "bubble.left.and.bubble.right", "Chats: \(chat.sessionTitle ?? "New Chat")") {
                controller.showChatMenu()
            }
            Spacer(minLength: 4)
            if activity.exchangeCount > 1 {
                PetScrubber(count: activity.exchangeCount, current: activity.exchangeCount - 1 - controller.reviewOffset) {
                    controller.showExchange(back: activity.exchangeCount - 1 - $0)
                }
            }
            headerButton("new", "square.and.pencil", "New Chat") { controller.startNewChat() }
            if activity.phase == .thinking || activity.phase == .working {
                headerButton("stop", "stop.circle", "Stop the reply") { chat.cancelStream() }
            }
            headerButton("open", "sidebar.right", "Continue in Chat") { controller.openChat() }
            headerButton("close", "xmark", "Hide") { controller.dismissBubble() }
        }
        .animation(BindStyle.Motion.fast, value: highlighted)
        .padding(.leading, 4)
        .padding(.trailing, 4)
        .frame(height: 28)
    }

    /// An icon button with a hover highlight that slides from one button to the next, as in the mark pill.
    private func headerButton(_ id: String, _ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 24, height: 22)
                .background {
                    if highlighted == id {
                        Capsule().fill(BindStyle.Color.hover).matchedGeometryEffect(id: "thumb", in: thumb)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { highlighted = $0 ? id : (highlighted == id ? nil : highlighted) }
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: Body

    private var hasBody: Bool {
        shownQuestion != nil || shownReply != nil || (past == nil && (!activity.steps.isEmpty || activity.error != nil))
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let question = shownQuestion { questionLine(question) }
            if past == nil {
                if activity.phase == .needsYou { needsYouRow }
                if !activity.steps.isEmpty && (activity.isLive || activity.reply == nil) { stepList }
            }
            if let reply = shownReply {
                replyView(reply)
            } else if past == nil, let error = activity.error, activity.phase == .failed {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Stepping through questions keeps the card as tall as the tallest answer seen, so it doesn't jump about.
        .frame(minHeight: controller.holdHeight, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controller.noteBodyHeight($0) }
        // A step to another question slides the words in from the side the swipe came from.
        .keyframeAnimator(initialValue: PetStepPose(), trigger: controller.stepTick) { view, pose in
            view.opacity(pose.opacity).offset(x: pose.x)
        } keyframes: { _ in
            KeyframeTrack(\.opacity) {
                MoveKeyframe(0.0)
                LinearKeyframe(1.0, duration: 0.16)
            }
            KeyframeTrack(\.x) {
                MoveKeyframe(reduceMotion ? 0 : (controller.stepsOlder ? -18 : 18))
                SpringKeyframe(0, duration: 0.3, spring: .smooth)
            }
        }
    }

    private func questionLine(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary.opacity(0.75))
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 10)
            .padding(.top, 2)
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(text)
    }

    private var needsYouRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
            Text("Waiting for your OK")
                .font(.system(size: 12))
            Spacer(minLength: 4)
            Button("Show") { controller.bringWindowForward() }
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(activity.steps) { step in
                HStack(spacing: 6) {
                    stepIndicator(step).frame(width: 12, height: 12)
                    Image(systemName: Self.symbol(for: step.name))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(step.title)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Agent steps")
    }

    @ViewBuilder
    private func stepIndicator(_ step: PetToolStepItem) -> some View {
        if step.status == .executing || step.status == .streaming {
            ProgressView().controlSize(.mini)
        } else if step.status == .pending {
            Image(systemName: "questionmark.circle.fill").font(.system(size: 10.5)).foregroundStyle(.orange)
        } else if step.isError || step.status == .denied {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(.red)
        } else {
            Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.secondary)
        }
    }

    /// The reply, as tall as it is up to a cap and then scrolling. It follows the newest words while it is being
    /// written, and is back at its top when it is done, so a long answer reads from the start.
    private func replyView(_ turn: Turn) -> some View {
        let live = past == nil && activity.isLive
        return ScrollViewReader { proxy in
            ScrollView(.vertical) {
                ChatBubbleView(
                    turn: turn,
                    resolveCitation: { chat.resolveCitation($0) },
                    onOpenCitation: { chat.openCitation(itemId: $0, anchor: $1) },
                    markdownTheme: .bind(),
                    sourceTitle: { chat.sourceTitle(for: $0) },
                    compact: true
                )
                .equatable()
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
                .id("reply")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight = $0 }
            }
            .frame(height: min(max(replyHeight, 1), controller.maxReplyHeight))
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(live ? .bottom : .top, for: .sizeChanges)
            .onChange(of: live) { _, nowLive in
                if !nowLive { proxy.scrollTo("reply", anchor: .top) }
            }
            .onChange(of: controller.stepTick) { _, _ in proxy.scrollTo("reply", anchor: .top) }
        }
    }

    // MARK: Reply field

    private var placeholder: String {
        if activity.asksQuestion { return "Answer…" }
        if chat.isStreaming { return "Queue a follow-up…" }
        return activity.question == nil ? "Ask about what you're reading…" : "Reply…"
    }

    private var replyField: some View {
        @Bindable var chat = chat
        let canSend = !chat.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.pendingAttachments.isEmpty
        return HStack(alignment: .bottom, spacing: 6) {
            // The composer's own field, so Return sends and ⇧, ⌘ and ⌥ with it make a new line, exactly as there.
            ChatInputTextView(
                text: $chat.inputText,
                placeholder: placeholder,
                contentHeight: $composerHeight,
                resetToken: chat.inputResetToken,
                fontSize: 12.5,
                minHeight: 24,
                maxHeight: 96,
                focusRef: focusRef,
                onSend: { controller.sendReply() },
                onPasteImage: { chat.addImageAttachment(imageData: $0) }
            )
            .frame(height: composerHeight)
            if !chat.pendingAttachments.isEmpty {
                Label("\(chat.pendingAttachments.count)", systemImage: "paperclip")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
                    .help("Attached to the next message")
            }
            Button("Send", systemImage: "arrow.up.circle.fill") { controller.sendReply() }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.4))
                .disabled(!canSend)
                .padding(.bottom, 3)
                .help("Send (Return)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(activity.asksQuestion ? Color.accentColor.opacity(0.06) : Color.clear)
    }

    // MARK: Tail

    private func tail(pointingUp: Bool) -> some View {
        GeometryReader { geo in
            let x = min(max(controller.tailCenterX - 10, 14), max(14, geo.size.width - 14))
            PetTailShape(pointingUp: pointingUp)
                .fill(.regularMaterial)
                .overlay(PetTailShape(pointingUp: pointingUp).stroke(BindStyle.Color.hairline, lineWidth: 1))
                .frame(width: 12, height: 6)
                .position(x: x, y: 3)
        }
        .frame(height: 6)
    }

    private static func symbol(for toolName: String) -> String {
        switch toolName {
        case "read", "outline": return "doc.text"
        case "search_document": return "doc.text.magnifyingglass"
        case "search_library": return "books.vertical"
        case "web_search": return "globe"
        case "navigate_workspace": return "macwindow"
        case "present_artifact": return "sparkles.rectangle.stack"
        case "update_memory": return "brain"
        case "set_chat_goal", "update_goal_notes", "propose_goal_change": return "flag"
        case "find_marks", "open_marks": return "highlighter"
        default: return "terminal"
        }
    }
}

/// The question counter, "7/7". Hovering it opens one tick per question, and a highlight sticks to the tick
/// under the pointer as in the mark pill; a click or drag goes to that question. Long chats show a window of ticks.
private struct PetScrubber: View {
    let count: Int
    /// Which question is showing, 0 being the first one asked.
    let current: Int
    let select: (Int) -> Void

    @State private var hovering = false
    @State private var highlighted: Int?
    @Namespace private var thumb

    private static let tickWidth: CGFloat = 14
    private static let maxTicks = 7

    private var visible: Int { min(count, Self.maxTicks) }
    private var first: Int { min(max(current - visible / 2, 0), count - visible) }

    var body: some View {
        ZStack(alignment: .trailing) {
            if hovering {
                HStack(spacing: 0) {
                    ForEach(first..<(first + visible), id: \.self) { index in
                        Circle()
                            .fill(index == current ? Color.primary : Color.secondary.opacity(0.45))
                            .frame(width: index == current ? 6 : 4, height: index == current ? 6 : 4)
                            .frame(width: Self.tickWidth, height: 22)
                            .background {
                                if highlighted == index {
                                    Capsule().fill(BindStyle.Color.hover).matchedGeometryEffect(id: "thumb", in: thumb)
                                }
                            }
                    }
                }
            } else {
                Text("\(current + 1)/\(count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 6)
            }
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .animation(BindStyle.Motion.fast, value: hovering)
        .animation(BindStyle.Motion.fast, value: highlighted)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hovering = true
                highlighted = index(at: point.x)
            case .ended:
                hovering = false
                highlighted = nil
            }
        }
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            if let index = index(at: value.location.x) { select(index) }
        })
        .help("Questions in this chat")
        .accessibilityElement()
        .accessibilityLabel("Question \(current + 1) of \(count)")
    }

    /// The tick under a point, when the ticks are open.
    private func index(at x: CGFloat) -> Int? {
        guard hovering else { return nil }
        let slot = Int(x / Self.tickWidth)
        guard slot >= 0, slot < visible else { return nil }
        return first + slot
    }
}

nonisolated private struct PetTailShape: Shape {
    let pointingUp: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if pointingUp {
            path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
        return path
    }
}
