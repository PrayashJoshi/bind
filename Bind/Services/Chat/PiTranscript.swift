import CryptoKit
import Foundation

// MARK: - Pi Message Representation

/// Reading and building pi `Message` structures stored as raw JSONValue.
nonisolated public enum PiMessage {
    public static func role(_ m: JSONValue) -> String? {
        m["role"]?.stringValue
    }

    /// The text blocks, joined. A user message may carry a bare string.
    public static func text(_ m: JSONValue) -> String {
        if let s = m["content"]?.stringValue { return s }
        return blocks(m, "text").compactMap { $0["text"]?.stringValue }.joined()
    }

    /// The thinking blocks, joined; nil when there is no thinking content.
    public static func thinking(_ m: JSONValue) -> String? {
        let text = blocks(m, "thinking").compactMap { $0["thinking"]?.stringValue }.joined()
        return text.isEmpty ? nil : text
    }

    /// Extracted tool calls from toolCall content blocks.
    public static func toolCalls(_ m: JSONValue) -> [ToolCall] {
        blocks(m, "toolCall").compactMap { block in
            guard let id = block["id"]?.stringValue,
                  let name = block["name"]?.stringValue else { return nil }
            var input: ToolInput = [:]
            if case .object(let args) = block["arguments"] {
                input.values = args
            }
            return ToolCall(id: id, name: name, input: input)
        }
    }

    /// The decoded image blocks, in order.
    public static func images(_ m: JSONValue) -> [Data] {
        blocks(m, "image")
            .compactMap { $0["data"]?.stringValue }
            .compactMap { Data(base64Encoded: $0) }
    }

    /// Timestamps are Unix milliseconds.
    public static func date(_ m: JSONValue) -> Date? {
        guard let ms = m["timestamp"]?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// What the provider reported, or nil when it reported nothing, as on a failed reply.
    public static func usage(_ m: JSONValue) -> TurnUsage? {
        guard let usage = m["usage"] else { return nil }
        let result = TurnUsage(
            input: usage["input"]?.intValue ?? 0,
            output: usage["output"]?.intValue ?? 0,
            cacheRead: usage["cacheRead"]?.intValue ?? 0,
            cacheWrite: usage["cacheWrite"]?.intValue ?? 0
        )
        return result.contextTokens > 0 ? result : nil
    }

    /// The error message if the turn ended in an error stop reason.
    public static func failure(_ m: JSONValue) -> String? {
        guard m["stopReason"]?.stringValue == "error" else { return nil }
        return m["errorMessage"]?.stringValue ?? "Provider error"
    }

    private static func blocks(_ m: JSONValue, _ type: String) -> [JSONValue] {
        guard case .array(let content) = m["content"] else { return [] }
        return content.filter { $0["type"]?.stringValue == type }
    }

    // MARK: - Building User Messages

    public enum Part: Sendable {
        case text(String)
        case image(data: String, mimeType: String)

        public var json: JSONValue {
            switch self {
            case .text(let text):
                return .object(["type": .string("text"), "text": .string(text)])
            case .image(let data, let mimeType):
                return .object([
                    "type": .string("image"),
                    "data": .string(data),
                    "mimeType": .string(mimeType)
                ])
            }
        }
    }

    public static func user(_ parts: [Part], at date: Date = Date()) -> JSONValue {
        .object([
            "role": .string("user"),
            "content": .array(parts.map(\.json)),
            "timestamp": .int(milliseconds(date))
        ])
    }

    public static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Converts attachments and user text into pi message parts.
    public static func userParts(for turn: Turn) -> [Part] {
        var parts: [Part] = []
        for attachment in turn.attachments {
            switch attachment.type {
            case .textSelection:
                if let text = attachment.textContent {
                    parts.append(.text("[\(attachment.label)]\n> \(text)\n"))
                }
            case .imageCapture:
                if let imageData = attachment.imageData {
                    if let text = attachment.textContent, !text.isEmpty {
                        parts.append(.text("[\(attachment.label)]\nText inside the region:\n> \(text)\n"))
                    }
                    parts.append(.image(data: imageData.base64EncodedString(), mimeType: "image/png"))
                }
            }
        }
        parts.append(.text(modelText(from: turn.content)))
        return parts
    }

    /// Strips UI-only skill markers (`[[skill:id]]`) from prompt text before sending to LLM.
    public static func modelText(from content: String) -> String {
        var remaining = content
        var skillIds: [String] = []

        while let startRange = remaining.range(of: "[[skill:") {
            let afterStart = startRange.upperBound
            guard let endRange = remaining[afterStart...].range(of: "]]") else { break }
            let rawSkill = String(remaining[afterStart..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawSkill.isEmpty { skillIds.append(rawSkill) }
            remaining.removeSubrange(startRange.lowerBound..<endRange.upperBound)
        }

        // Clean up any double spaces created by inline removal
        while let doubleSpace = remaining.range(of: "  ") {
            remaining.replaceSubrange(doubleSpace, with: " ")
        }

        let text = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if skillIds.isEmpty { return text.isEmpty ? "Go" : text }
        return (text.isEmpty || text == "/") ? (skillIds.first ?? "Go") : text
    }
}

// MARK: - Pi v3 Session JSONL Parser

nonisolated public enum PiSession {
    /// Bind's custom entry type stored in JSONL for UI display metadata.
    public static let displayType = "bind.display"

    public struct Display: Codable, Sendable {
        public var targetId: String?
        public var content: String?
        public var metadata: [String: String]?
        public var attachments: [TurnAttachment]?
        public var thinkingSeconds: Double?

        public init(
            targetId: String? = nil,
            content: String? = nil,
            metadata: [String: String]? = nil,
            attachments: [TurnAttachment]? = nil,
            thinkingSeconds: Double? = nil
        ) {
            self.targetId = targetId
            self.content = content
            self.metadata = metadata
            self.attachments = attachments
            self.thinkingSeconds = thinkingSeconds
        }

        public mutating func merge(_ other: Display) {
            if let c = other.content { self.content = c }
            if let m = other.metadata { self.metadata = m }
            if let a = other.attachments { self.attachments = a }
            if let t = other.thinkingSeconds { self.thinkingSeconds = t }
        }
    }

    /// Builds the display dictionary sent to `chat/send` and recorded as `bind.display`.
    public static func display(for turn: Turn) -> [String: JSONValue]? {
        let attachments = turn.attachments.map { a in
            TurnAttachment(
                id: a.id,
                type: a.type,
                label: a.label,
                textContent: a.textContent,
                filePath: a.filePath,
                imageData: nil, // Do not persist raw pixels in display entry
                pageIndex: a.pageIndex
            )
        }
        let display = Display(
            content: turn.content,
            metadata: turn.metadata.isEmpty ? nil : turn.metadata,
            attachments: attachments.isEmpty ? nil : attachments
        )
        guard let data = try? JSONEncoder().encode(display),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let dict) = json else {
            return nil
        }
        return dict
    }

    /// Reads all entries from a JSONL file, splitting strictly on 0x0A (LF).
    public static func read(_ url: URL) throws -> [JSONValue] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        return try read(from: data)
    }

    /// Parses JSONL bytes into JSONValues.
    public static func read(from data: Data) throws -> [JSONValue] {
        let assembler = LineAssembler()
        let lines = assembler.take(data) + assembler.flush()
        let decoder = JSONDecoder()
        var entries: [JSONValue] = []
        for line in lines {
            if let entry = try? decoder.decode(JSONValue.self, from: line) {
                entries.append(entry)
            }
        }
        return entries
    }

    /// Folds raw pi v3 JSONL entries into an ordered list of Turns.
    public static func turns(from entries: [JSONValue]) -> [Turn] {
        var displays: [String: Display] = [:]
        for entry in entries where entry["type"]?.stringValue == "custom"
            && entry["customType"]?.stringValue == displayType {
            guard let dataVal = entry["data"],
                  let encoded = try? JSONEncoder().encode(dataVal),
                  let display = try? JSONDecoder().decode(Display.self, from: encoded),
                  let target = display.targetId else {
                continue
            }
            var existing = displays[target] ?? Display(targetId: target)
            existing.merge(display)
            displays[target] = existing
        }

        var turns: [Turn] = []
        for entry in entries {
            if entry["type"]?.stringValue == "compaction", let last = turns.indices.last {
                turns[last].markCompacted()
            }
            guard entry["type"]?.stringValue == "message", let id = entry["id"]?.stringValue, let m = entry["message"] else { continue }
            let display = displays[id]
            let timestamp = PiMessage.date(m) ?? Date()

            switch PiMessage.role(m) {
            case "user":
                turns.append(Turn(
                    id: turnId(id),
                    role: .user,
                    content: display?.content ?? PiMessage.text(m),
                    timestamp: timestamp,
                    isStreaming: false,
                    metadata: display?.metadata ?? [:],
                    error: nil,
                    attachments: restoreAttachments(display?.attachments ?? [], images: PiMessage.images(m)),
                    toolUses: []
                ))

            case "assistant":
                let records = PiMessage.toolCalls(m).map { call -> ToolUseRecord in
                    var record = ToolUseRecord(from: call)
                    record.status = .completed
                    return record
                }
                // A failed attempt the harness retried is not part of the conversation.
                if let last = turns.last, last.role == .assistant, last.error != nil {
                    turns.removeLast()
                }
                let turn = Turn(
                    id: turnId(id),
                    role: .assistant,
                    content: PiMessage.text(m),
                    timestamp: timestamp,
                    isStreaming: false,
                    metadata: display?.metadata ?? [:],
                    error: PiMessage.failure(m),
                    attachments: [],
                    toolUses: records,
                    thinking: PiMessage.thinking(m),
                    thinkingSeconds: display?.thinkingSeconds,
                    usage: PiMessage.usage(m)
                )
                turns.append(turn)

            case "toolResult":
                guard let callId = m["toolCallId"]?.stringValue,
                      let tIdx = turns.lastIndex(where: { $0.toolUses.contains { $0.id == callId } }),
                      let rIdx = turns[tIdx].toolUses.firstIndex(where: { $0.id == callId }) else {
                    continue
                }
                turns[tIdx].toolUses[rIdx].result = PiMessage.text(m)
                turns[tIdx].toolUses[rIdx].isError = m["isError"]?.boolValue ?? false
                let denied = m["details"]?["denied"]?.boolValue ?? false
                turns[tIdx].toolUses[rIdx].status = denied ? .denied : .completed

            default:
                continue
            }
        }
        return turns
    }

    /// Produces a deterministic UUID from an entry ID (8-char hex or UUID string).
    public static func turnId(_ entryId: String) -> UUID {
        if let uuid = UUID(uuidString: entryId) {
            return uuid
        }
        if entryId.count == 8, let uuid = UUID(uuidString: "\(entryId)-0000-4000-8000-000000000000") {
            return uuid
        }
        var hasher = SHA256()
        hasher.update(data: Data(entryId.utf8))
        let digest = Data(hasher.finalize())
        let b = Array(digest.prefix(16))
        return UUID(uuid: (
            b[0], b[1], b[2], b[3],
            b[4], b[5], b[6], b[7],
            b[8], b[9], b[10], b[11],
            b[12], b[13], b[14], b[15]
        ))
    }

    private static func restoreAttachments(_ stored: [TurnAttachment], images: [Data]) -> [TurnAttachment] {
        var imagesQueue = images[...]
        var result = stored.map { a -> TurnAttachment in
            guard a.type == .imageCapture, let data = imagesQueue.popFirst() else { return a }
            return TurnAttachment(
                id: a.id,
                type: a.type,
                label: a.label,
                textContent: a.textContent,
                filePath: a.filePath,
                imageData: data,
                pageIndex: a.pageIndex
            )
        }
        result += imagesQueue.map { TurnAttachment(type: .imageCapture, label: "Image", imageData: $0) }
        return result
    }
}
