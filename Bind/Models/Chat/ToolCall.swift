import Foundation

// MARK: - Tool Category

nonisolated public enum ToolCategory: String, Codable, Sendable {
    case readOnly
    case workspaceUI
    case write
    case external
}

// MARK: - Tool Input

nonisolated public struct ToolInput: Codable, Sendable, Hashable, ExpressibleByDictionaryLiteral {
    public var values: [String: JSONValue]

    public init(values: [String: JSONValue] = [:]) {
        self.values = values
    }

    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self.values = Dictionary(uniqueKeysWithValues: elements)
    }

    public init(jsonObject: [String: Any]) {
        self.values = jsonObject.mapValues(JSONValue.init(any:))
    }

    public init(from decoder: Decoder) throws {
        self.values = try [String: JSONValue](from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try values.encode(to: encoder)
    }

    public subscript(key: String) -> String? {
        values[key]?.scalarString
    }

    public func int(forKey key: String) -> Int? {
        values[key]?.intValue
    }

    public func bool(forKey key: String) -> Bool? {
        values[key]?.boolValue
    }

    public func object(forKey key: String) -> [String: JSONValue]? {
        values[key]?.objectValue
    }

    public var stringValues: [String: String] {
        values.compactMapValues(\.scalarString)
    }

    public var jsonObject: [String: Any] {
        values.mapValues(\.anyValue)
    }
}

// MARK: - Tool Call

nonisolated public struct ToolCall: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let input: ToolInput

    public init(id: String, name: String, input: ToolInput) {
        self.id = id
        self.name = name
        self.input = input
    }
}

// MARK: - Tool Use Status & Record

nonisolated public enum ToolUseStatus: String, Codable, Sendable {
    case streaming
    case pending = "awaitingConfirmation"
    case executing
    case completed
    case denied
}

nonisolated public struct ToolUseRecord: Identifiable, Codable, Equatable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let input: ToolInput
    public var result: String?
    public var isError: Bool
    public var status: ToolUseStatus
    /// What a running tool last said it was doing. Shown live and never saved.
    public var liveStatus: String?

    public init(streamingId id: String, name: String, input: ToolInput) {
        self.id = id
        self.name = name
        self.input = input
        self.result = nil
        self.isError = false
        self.status = .streaming
    }

    public init(from toolCall: ToolCall) {
        self.id = toolCall.id
        self.name = toolCall.name
        self.input = toolCall.input
        self.result = nil
        self.isError = false
        self.status = .executing
    }

    public init(
        id: String,
        name: String,
        input: ToolInput,
        result: String? = nil,
        isError: Bool = false,
        status: ToolUseStatus = .executing
    ) {
        self.id = id
        self.name = name
        self.input = input
        self.result = result
        self.isError = isError
        self.status = status
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        input = try container.decode(ToolInput.self, forKey: .input)
        result = try container.decodeIfPresent(String.self, forKey: .result)
        isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        status = try container.decodeIfPresent(ToolUseStatus.self, forKey: .status) ?? (result != nil ? .completed : .executing)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, input, result, isError, status
    }
}
