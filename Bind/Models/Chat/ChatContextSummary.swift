import Foundation

nonisolated public struct QueuedChatMessage: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let text: String
}

/// Follow-ups waiting on the current reply. The harness only reports how many remain.
nonisolated struct ChatFollowUpQueue: Equatable {
    private(set) var messages: [QueuedChatMessage] = []
    private var lastReport = 0

    mutating func add(_ message: QueuedChatMessage) { messages.append(message) }

    mutating func remove(_ id: UUID) { messages.removeAll { $0.id == id } }

    /// The queue only empties from the front, so a drop in the count says how many were taken.
    /// Comparing changes, not totals, keeps a message added a moment before the report.
    mutating func report(waiting: Int) {
        let taken = max(0, lastReport - waiting)
        lastReport = waiting
        messages.removeFirst(min(taken, messages.count))
    }

    mutating func clear() {
        messages = []
        lastReport = 0
    }
}

/// What a chat has used: the meter under the composer and the card that peeks above it.
/// Built when a message ends, so streaming never pays for it.
nonisolated public struct ChatContextSummary: Equatable, Sendable {
    public struct Document: Equatable, Sendable, Identifiable {
        public let id: String
        public let title: String
        /// 1-based, ascending.
        public let pages: [Int]

        /// "p. 113\u{2013}119, 143 +2"
        public var pageLabel: String? {
            guard let first = pages.first else { return nil }
            var ranges: [(Int, Int)] = [(first, first)]
            for page in pages.dropFirst() {
                if page == ranges[ranges.count - 1].1 + 1 { ranges[ranges.count - 1].1 = page } else { ranges.append((page, page)) }
            }
            let shown = ranges.prefix(3).map { $0.0 == $0.1 ? "\($0.0)" : "\($0.0)\u{2013}\($0.1)" }.joined(separator: ", ")
            return "p. \(shown)" + (ranges.count > 3 ? " +\(ranges.count - 3)" : "")
        }
    }

    public enum Level: Equatable, Sendable { case low, middle, high }

    /// pi compacts when a chat reaches the window less this reserve (its default).
    static let compactionReserve = 16_384

    public private(set) var documents: [Document] = []
    public private(set) var skills: [String] = []
    public private(set) var contextTokens: Int?
    public private(set) var compactionPoint: Int?

    public init() {}

    public init(turns: [Turn], documents: [(itemId: String, title: String?, pages: [Int])], contextWindow: Int?) {
        self.documents = documents.map {
            Document(id: $0.itemId, title: $0.title ?? "Document", pages: $0.pages.map { $0 + 1 })
        }
        for turn in turns {
            for use in turn.toolUses where use.name == "read" && !use.isError {
                guard let name = Self.skillName(path: use.input["path"]), !skills.contains(name) else { continue }
                skills.append(name)
            }
        }
        // A compaction voids everything reported before it, until the next reply.
        for turn in turns.reversed() {
            if let usage = turn.usage {
                contextTokens = usage.contextTokens
                break
            }
            if turn.isCompacted { break }
        }
        compactionPoint = contextWindow.flatMap { $0 > 0 ? max($0 - Self.compactionReserve, $0 / 2) : nil }
    }

    /// "pdf-tools/SKILL.md" is the skill "pdf-tools".
    private static func skillName(path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let folders = path.split(separator: "/").dropLast()
        return folders.last.map(String.init) ?? (path as NSString).deletingPathExtension
    }

    public var hasUsedAnything: Bool { !documents.isEmpty || !skills.isEmpty }

    /// How full the chat is, measured against where compaction starts. Can pass 1 just before it runs.
    public var fraction: Double? {
        guard let contextTokens, let compactionPoint else { return nil }
        return Double(contextTokens) / Double(compactionPoint)
    }

    public var level: Level {
        switch fraction ?? 0 {
        case ..<0.5: return .low
        case ..<0.8: return .middle
        default: return .high
        }
    }
}
