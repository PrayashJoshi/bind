import AppKit
import SwiftUI

/// Messages waiting for the current reply. Always visible, because they're still to come.
struct ChatQueuedMessages: View {
    let chatVM: ChatViewModel
    private static let visible = 3

    var body: some View {
        let messages = chatVM.queuedMessages
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(messages.prefix(Self.visible)) { message in
                    Label(message.text, systemImage: "clock")
                        .lineLimit(1)
                }
                if messages.count > Self.visible {
                    Text("\(messages.count - Self.visible) more queued")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 4)
        }
    }
}

/// The bar under the composer: how full the chat is.
struct ChatContextMeter: View {
    let chatVM: ChatViewModel

    var body: some View {
        let summary = chatVM.contextSummary
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(BindStyle.Color.hairline)
                Capsule()
                    .fill(color(summary.level))
                    .frame(width: proxy.size.width * min(max(summary.fraction ?? 0, 0), 1))
            }
        }
        .frame(height: 3)
        .frame(height: 11)
        .contentShape(Rectangle())
        .help(help(summary))
    }

    private func color(_ level: ChatContextSummary.Level) -> Color {
        switch level {
        case .low: return .accentColor
        case .middle: return .orange
        case .high: return .red
        }
    }

    private func help(_ summary: ChatContextSummary) -> String {
        guard let fraction = summary.fraction else { return "Hold Control to see what this chat has used" }
        return "\(Int((fraction * 100).rounded()))% of the room before older messages are summarized. Hold Control to see what this chat has used."
    }
}

extension View {
    /// Draws `card` behind this view, rising above it with its lower edge tucked underneath.
    func peeking<Card: View>(tuck: CGFloat, @ViewBuilder card: () -> Card) -> some View {
        background(alignment: .top) {
            card()
                // Without this the card is squeezed to this view's height and overflows both ways.
                .fixedSize(horizontal: false, vertical: true)
                .alignmentGuide(.top) { $0[.bottom] - tuck }
                .allowsHitTesting(false)
        }
    }
}

/// While Control is held, shows what the chat has used on a card behind the composer. It's a
/// glance, so there's nothing to click. A bare modifier can't be a `BindAction`, so it's watched here.
struct ChatContextPeek: ViewModifier {
    let chatVM: ChatViewModel

    @State private var isHeld = false
    @State private var hold: Task<Void, Never>?
    @State private var monitor: Any?

    private static let holdDelay = Duration.milliseconds(200)
    static let tuck: CGFloat = 12

    func body(content: Content) -> some View {
        content
            .peeking(tuck: Self.tuck) {
                if isHeld, chatVM.contextSummary.hasUsedAnything {
                    ChatContextCard(summary: chatVM.contextSummary)
                }
            }
            .onAppear {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                    controlChanged(event.modifierFlags.intersection([.shift, .control, .option, .command]) == .control)
                    return event
                }
            }
            .onDisappear {
                controlChanged(false)
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }
    }

    private func controlChanged(_ held: Bool) {
        guard held else {
            hold?.cancel()
            hold = nil
            if isHeld { isHeld = false }
            return
        }
        guard hold == nil else { return }
        hold = Task {
            try? await Task.sleep(for: Self.holdDelay)
            if !Task.isCancelled { isHeld = true }
        }
    }
}

private struct ChatContextCard: View {
    let summary: ChatContextSummary
    private static let visibleFiles = 6

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                heading("Files")
                ForEach(summary.documents.prefix(Self.visibleFiles)) { document in
                    HStack(spacing: 6) {
                        Text(document.title).lineLimit(1).truncationMode(.middle)
                        if let pages = document.pageLabel {
                            Text(pages).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                    }
                }
                if summary.documents.count > Self.visibleFiles {
                    Text("\(summary.documents.count - Self.visibleFiles) more").foregroundStyle(.secondary)
                }
                if summary.documents.isEmpty { none }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 3) {
                heading("Skills")
                ForEach(summary.skills, id: \.self) { Text($0).lineLimit(1) }
                if summary.skills.isEmpty { none }
            }
            .frame(maxWidth: 120, alignment: .trailing)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8 + ChatContextPeek.tuck)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: BindStyle.Radius.control).fill(BindStyle.Color.pane))
        .overlay(RoundedRectangle(cornerRadius: BindStyle.Radius.control).stroke(BindStyle.Color.hairline, lineWidth: 1))
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
    }

    private var none: some View { Text("None").foregroundStyle(.tertiary) }
}
