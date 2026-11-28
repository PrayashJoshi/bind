import Foundation

/// One JSON-RPC 2.0 envelope, in either direction over stdio.
nonisolated public struct RPCEnvelope: Codable, Sendable {
    public var jsonrpc: String = "2.0"
    /// Absent on notifications.
    public var id: String?
    /// Absent on responses.
    public var method: String?
    public var params: JSONValue?
    public var result: JSONValue?
    public var error: RPCErrorObject?

    public enum Kind: Sendable {
        case request(id: String, method: String)
        case notification(method: String)
        case response(id: String)
        case failure(id: String, error: RPCErrorObject)
        case malformed
    }

    public var kind: Kind {
        if let method {
            if let id { return .request(id: id, method: method) }
            return .notification(method: method)
        }
        guard let id else { return .malformed }
        if let error { return .failure(id: id, error: error) }
        return .response(id: id)
    }

    public static func request(id: String, method: String, params: JSONValue?) -> RPCEnvelope {
        RPCEnvelope(jsonrpc: "2.0", id: id, method: method, params: params, result: nil, error: nil)
    }

    public static func notification(method: String, params: JSONValue?) -> RPCEnvelope {
        RPCEnvelope(jsonrpc: "2.0", id: nil, method: method, params: params, result: nil, error: nil)
    }

    public static func response(id: String, result: JSONValue?) -> RPCEnvelope {
        RPCEnvelope(jsonrpc: "2.0", id: id, method: nil, params: nil, result: result ?? .object([:]), error: nil)
    }

    public static func failure(id: String, code: Int, message: String, data: JSONValue? = nil) -> RPCEnvelope {
        RPCEnvelope(jsonrpc: "2.0", id: id, method: nil, params: nil, result: nil, error: RPCErrorObject(code: code, message: message, data: data))
    }
}

/// JSON-RPC 2.0 error representation.
nonisolated public struct RPCErrorObject: Codable, Error, LocalizedError, Sendable {
    public var code: Int
    public var message: String
    public var data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public var errorDescription: String? { message }

    public var isAuthFailure: Bool {
        code == RPCErrorCode.providerAuth
    }

    public var isRetryable: Bool {
        code == RPCErrorCode.providerRateLimit || code == RPCErrorCode.providerUnavailable
    }

    public var retryAfterSeconds: Int? {
        guard case .object(let fields)? = data else {
            return nil
        }
        return fields["retryAfter"]?.intValue
    }
}

/// Events yielded by a streaming JSON-RPC call.
nonisolated public enum RPCStreamEvent: Sendable {
    case notification(method: String, params: JSONValue?)
    case request(id: String, method: String, params: JSONValue?)
}

/// Encoding / decoding helpers between strongly-typed Swift models and JSONValue.
nonisolated public enum RPCCoding {
    public static func fragment<T: Encodable>(_ value: T) throws -> JSONValue {
        if let fragment = value as? JSONValue {
            return fragment
        }
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(JSONValue.self, from: data)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from fragment: JSONValue?) throws -> T {
        if type == JSONValue.self {
            return (fragment ?? .null) as! T
        }
        if type == RPCEmpty.self {
            return RPCEmpty() as! T
        }
        let effectiveFragment = fragment ?? .object([:])
        let data = try JSONEncoder().encode(effectiveFragment)
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// Empty result type for requests whose success is the absence of an error.
nonisolated public struct RPCEmpty: Codable, Sendable {}
