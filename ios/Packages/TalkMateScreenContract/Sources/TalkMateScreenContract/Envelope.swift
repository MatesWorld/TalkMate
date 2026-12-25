import Foundation

/// How a message is written and read: dates are ISO 8601 with an offset.
public enum BridgeJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Why a request was refused. `badParams` also covers a value the app does not allow.
public enum BridgeError: String, Error, CaseIterable, Sendable {
    case unknownMethod = "unknown_method"
    case badParams = "bad_params"
    case notFound = "not_found"
    /// The app has not opened its storage yet.
    case notReady = "not_ready"
    case failed
}

/// A request from the screens: `{"t":"req","id":1,"m":"usage.get","p":{…}}`.
public struct BridgeRequest: Sendable {
    public let id: Int
    public let method: String
    private let json: Data

    private struct Head: Decodable { let t: String; let id: Int; let m: String }
    private struct Body<P: Decodable>: Decodable { let p: P }

    /// Nil for anything that is not a request.
    public init?(_ json: String) {
        let data = Data(json.utf8)
        guard let head = try? JSONDecoder().decode(Head.self, from: data), head.t == "req" else { return nil }
        (id, method, self.json) = (head.id, head.m, data)
    }

    /// The request's parameters. Throws a `DecodingError` when they are not what the method takes.
    public func parameters<P: Decodable>(_ type: P.Type = P.self) throws -> P {
        try BridgeJSON.decoder().decode(Body<P>.self, from: json).p
    }
}

/// The answers and events the app sends, as JSON text.
public enum BridgeReply {
    private struct Success<R: Encodable>: Encodable { var t = "res"; let id: Int; var ok = true; let r: R? }
    private struct Refusal: Encodable {
        struct Code: Encodable { let code: String }
        var t = "res"; let id: Int; var ok = false; let e: Code
    }
    private struct Event<P: Encodable>: Encodable { var t = "evt"; let n: String; let p: P? }
    private struct Nothing: Encodable {}

    /// `{"t":"res","id":1,"ok":true,"r":{…}}`, without `r` for a method that answers nothing.
    public static func success(_ id: Int, _ result: (any Encodable)?) -> String? {
        func write<R: Encodable>(_ result: R) -> String? { text(Success(id: id, r: result)) }
        guard let result else { return text(Success<Nothing>(id: id, r: nil)) }
        return write(result)
    }

    /// `{"t":"res","id":1,"ok":false,"e":{"code":"…"}}`.
    public static func refusal(_ id: Int, _ error: BridgeError) -> String? {
        text(Refusal(id: id, e: .init(code: error.rawValue)))
    }

    /// `{"t":"evt","n":"settings.changed","p":{…}}`, without `p` for an event that carries nothing.
    public static func event(_ event: BridgeEvent, _ payload: (any Encodable)?) -> String? {
        func write<P: Encodable>(_ payload: P) -> String? { text(Event(n: event.rawValue, p: payload)) }
        guard let payload else { return text(Event<Nothing>(n: event.rawValue, p: nil)) }
        return write(payload)
    }

    private static func text(_ value: some Encodable) -> String? {
        (try? BridgeJSON.encoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// A value that is written as `null` when there is none, where Swift would leave the field out.
/// The screens' schemas expect every field of a result.
@propertyWrapper
public struct Null<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var wrappedValue: Value?

    public init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        wrappedValue = container.decodeNil() ? nil : try container.decode(Value.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
    }
}

extension KeyedDecodingContainer {
    /// A missing field reads as none, as an optional's does.
    public func decode<Value>(_ type: Null<Value>.Type, forKey key: Key) throws -> Null<Value> {
        try decodeIfPresent(type, forKey: key) ?? Null(wrappedValue: nil)
    }
}
