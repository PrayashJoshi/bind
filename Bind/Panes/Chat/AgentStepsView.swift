import AppKit
import SwiftUI
import BindMarkdownUI

// MARK: - Step Types

public enum AgentStep: Identifiable, Sendable {
    case thinking(id: String, text: String, seconds: Double?, isLive: Bool)
    case note(id: String, text: String)
    case tool(ToolUseRecord)

    public var id: String {
        switch self {
        case .thinking(let id, _, _, _), .note(let id, _):
            return id
        case .tool(let record):
            return record.id
        }
    }
}

public enum ChatDisplayItem: Identifiable {
    case turn(Turn)
    case steps(id: String, steps: [AgentStep], isLive: Bool)
    /// A line about the reply below it, such as which model wrote it.
    case notice(id: String, text: String)

    public var id: String {
        switch self {
        case .turn(let turn):
            return turn.id.uuidString
        case .steps(let id, _, _), .notice(let id, _):
            return id
        }
    }

    /// Merges thinking, notes, and tool calls into single step groups per assistant turn.
    public static func build(from turns: [Turn], isStreaming: Bool) -> [ChatDisplayItem] {
        var items: [ChatDisplayItem] = []

        for (index, turn) in turns.enumerated() {
            let isLastTurn = index == turns.count - 1

            guard turn.role == .assistant else {
                items.append(.turn(turn))
                continue
            }

            if let note = turn.modelNote {
                items.append(.notice(id: "notice-\(turn.id.uuidString)", text: note))
            }

            var steps: [AgentStep] = []

            // 1. Thinking step
            if let thinking = turn.thinking, !thinking.isEmpty {
                let live = turn.isStreaming && turn.thinkingSeconds == nil && turn.content.isEmpty && turn.toolUses.isEmpty
                steps.append(.thinking(
                    id: "thinking-\(turn.id.uuidString)",
                    text: thinking,
                    seconds: turn.thinkingSeconds,
                    isLive: live
                ))
            }

            let text = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            let isShortNote = !turn.toolUses.isEmpty && !text.isEmpty && text.count <= 100 && !text.contains("\n")

            // 2. Note step (short pre-tool text)
            if isShortNote {
                steps.append(.note(id: "note-\(turn.id.uuidString)", text: text))
            }

            // 3. Tool records
            for record in turn.toolUses {
                steps.append(.tool(record))
            }

            // Emit steps if present
            if !steps.isEmpty {
                let live = isStreaming && isLastTurn && (turn.isStreaming || turn.toolUses.contains { $0.status == .executing || $0.status == .streaming })
                items.append(.steps(id: "steps-\(turn.id.uuidString)", steps: steps, isLive: live))
            }

            // Emit prose bubble if substantive text exists or if there's an error
            if (!text.isEmpty && !isShortNote) || turn.error != nil {
                items.append(.turn(turn))
            }
        }

        return items
    }
}

/// Compact collapsible row above assistant prose showing "Thought for Xs · Read N pages",
/// expanding on click with BindStyle.Motion.fast.
public struct AgentStepsView: View {
    public let steps: [AgentStep]
    public let isLive: Bool
    public var theme: MarkdownTheme = .bind()

    @State private var isExpanded: Bool = false
    @State private var isHovered: Bool = false

    public init(steps: [AgentStep], isLive: Bool, theme: MarkdownTheme = .bind()) {
        self.steps = steps
        self.isLive = isLive
        self.theme = theme
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerButton

            if isExpanded || isLive {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps) { step in
                        stepRow(step)
                    }
                }
                .padding(.leading, 18)
                .padding(.top, 4)
                .padding(.bottom, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 2)
        .animation(BindStyle.Motion.fast, value: isExpanded)
    }

    private var headerButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12)

                if isLive {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Text(summaryTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var summaryTitle: String {
        // The rows below already say what a running step is doing; repeating it here doubled it.
        if isLive, steps.contains(where: { if case .tool = $0 { return true } else { return false } }) {
            return "Working\u{2026}"
        }
        var parts: [String] = []

        // Thinking duration
        for step in steps {
            if case .thinking(_, _, let seconds, let live) = step {
                if live {
                    parts.append("Thinking…")
                } else if let seconds, seconds >= 1 {
                    parts.append(String(format: "Thought for %.0fs", seconds))
                } else {
                    parts.append("Thought")
                }
                break
            }
        }

        // Tools count
        let toolCount = steps.filter {
            if case .tool = $0 { return true }
            return false
        }.count

        if toolCount > 0 {
            parts.append(toolCount == 1 ? "1 step" : "\(toolCount) steps")
        }

        if parts.isEmpty {
            return isLive ? "Working…" : "Agent steps"
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func stepRow(_ step: AgentStep) -> some View {
        switch step {
        case .thinking(_, let text, _, _):
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(isExpanded ? nil : 3)
            }
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(BindStyle.Color.hover)
            )

        case .note(_, let text):
            Text(text)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.secondary)

        case .tool(let record):
            VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: toolIcon(for: record.name))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                Text(ToolActivity.title(record))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if record.status == .executing || record.status == .streaming {
                    ProgressView().controlSize(.mini)
                } else if record.isError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                } else {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            if let offer = ToolActivity.pageOffer(record) {
                // The reader had moved, so the agent's jump became theirs to make. It records Back like any jump.
                Button("Go to p. \(offer.page)") { LinkNavigator.shared.layout?.jumpToPage(offer.page, tabQuery: offer.tab) }
                    .controlSize(.small)
                    .padding(.leading, 17)
            }
            let details = ToolActivity.details(record)
            ForEach(Array(details.enumerated()), id: \.offset) { index, line in
                Text((index == details.count - 1 ? "\u{2514} " : "\u{251C} ") + line)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 17)
            }
            }
            .padding(.vertical, 2)
        }
    }

    private func toolIcon(for name: String) -> String {
        switch name {
        case "read", "read_document": return "doc.text"
        case "search_document", "search_library": return "magnifyingglass"
        case "web_search": return "globe"
        case "update_memory": return "brain"
        case "navigate_workspace": return "arrow.turn.up.right"
        case "present_artifact": return "sparkles.rectangle.stack"
        default: return "wrench.and.screwdriver"
        }
    }
}
