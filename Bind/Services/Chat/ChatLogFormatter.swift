import Foundation

/// Lightweight formatter for exporting conversation turns into diagnostic Markdown and raw JSON logs.
nonisolated public enum ChatLogFormatter {
    /// Formats the conversation into a comprehensive, readable Markdown diagnostic log.
    public static func formatMarkdown(
        turns: [Turn],
        sessionTitle: String?,
        sessionId: UUID,
        modelLabel: String?
    ) -> String {
        var lines: [String] = []
        lines.reserveCapacity(turns.count * 8 + 10)

        // Header
        let title = (sessionTitle?.isEmpty ?? true) ? "New Chat" : sessionTitle!
        lines.append("# Chat Log: \(title)")
        lines.append("- **Session ID:** `\(sessionId.uuidString)`")
        if let model = modelLabel, !model.isEmpty {
            lines.append("- **Model:** `\(model)`")
        }
        lines.append("- **Exported:** \(Date().formatted(date: .abbreviated, time: .standard))")
        lines.append("- **Turns:** \(turns.count)")
        lines.append("")
        lines.append("---")
        lines.append("")

        if turns.isEmpty {
            lines.append("*(No conversation messages yet)*")
            return lines.joined(separator: "\n")
        }

        for (index, turn) in turns.enumerated() {
            let roleHeader = turn.role.rawValue.capitalized
            let timeStr = turn.timestamp.formatted(date: .abbreviated, time: .standard)
            lines.append("## \(index + 1). \(roleHeader) · \(timeStr)")
            lines.append("")

            // Attachments (User)
            if !turn.attachments.isEmpty {
                for attachment in turn.attachments {
                    lines.append("📎 **Attachment [\(attachment.label)]**")
                    if let text = attachment.textContent, !text.isEmpty {
                        lines.append("```")
                        lines.append(text)
                        lines.append("```")
                    }
                }
                lines.append("")
            }

            // Thinking block (Assistant reasoning)
            if let thinking = turn.thinking, !thinking.isEmpty {
                let durationStr = turn.thinkingSeconds.map { String(format: "%.1fs", $0) } ?? "completed"
                lines.append("### 💭 Thought (\(durationStr))")
                lines.append("")
                // Indent thinking as blockquote for clean visual hierarchy
                let quoted = thinking
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }
                    .joined(separator: "\n")
                lines.append(quoted)
                lines.append("")
            }

            // Tool uses
            if !turn.toolUses.isEmpty {
                lines.append("### 🛠️ Actions & Tool Calls (\(turn.toolUses.count))")
                lines.append("")
                for tool in turn.toolUses {
                    let statusLabel = tool.isError ? "failed" : tool.status.rawValue
                    lines.append("#### `\(tool.name)` · [\(statusLabel)]")
                    lines.append("- **Call ID:** `\(tool.id)`")

                    // Arguments
                    let argsObject = tool.input.jsonObject
                    if !argsObject.isEmpty,
                       let data = try? JSONSerialization.data(withJSONObject: argsObject, options: [.prettyPrinted, .sortedKeys]),
                       let jsonStr = String(data: data, encoding: .utf8) {
                        lines.append("- **Parameters:**")
                        lines.append("```json")
                        lines.append(jsonStr)
                        lines.append("```")
                    } else if !tool.input.values.isEmpty {
                        lines.append("- **Parameters:** `\(tool.input.stringValues)`")
                    }

                    // Result / Error
                    if let result = tool.result, !result.isEmpty {
                        lines.append("- **\(tool.isError ? "Error Output" : "Result"):**")
                        lines.append("```")
                        lines.append(result)
                        lines.append("```")
                    }
                    lines.append("")
                }
            }

            // Response / Prompt content
            if !turn.content.isEmpty {
                lines.append(turn.content)
                lines.append("")
            }

            // Error
            if let error = turn.error, !error.isEmpty {
                lines.append("❌ **Error:** \(error)")
                lines.append("")
            }

            lines.append("---")
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    /// Returns the raw JSONL string from disk if available, or serializes turns to JSON.
    public static func formatRawJSONL(
        sessionId: UUID,
        store: SessionStore,
        turns: [Turn]
    ) -> String {
        let fileURL = store.fileURL(for: sessionId)
        if FileManager.default.fileExists(atPath: fileURL.path),
           let contents = try? String(contentsOf: fileURL, encoding: .utf8),
           !contents.isEmpty {
            return contents
        }

        // Fallback: encode in-memory turns to pretty JSON
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(turns),
           let json = String(data: data, encoding: .utf8) {
            return json
        }

        return "[]"
    }
}
