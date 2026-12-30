import CoreFoundation
import Foundation
import Testing
@testable import TalkMateScreenContract

/// `ios/AppScreens/contract/examples.json` is the one set of examples both sides are held to: the
/// TypeScript schemas parse it in `contract/bridge.test.ts`, and these tests read and write it
/// with the Swift types.
struct ExamplesTests {
    private static let file = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AppScreens/contract/examples.json")

    private let methods: [String: [[String: Any]]]
    private let events: [String: [Any]]

    init() throws {
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: Self.file)) as? [String: Any])
        methods = try #require(root["methods"] as? [String: [[String: Any]]])
        events = try #require(root["events"] as? [String: [Any]])
    }

    @Test func methodsAreTheContracts() {
        #expect(Set(methods.keys) == Set(BridgeMethod.allCases.map(\.rawValue)))
        #expect(methods.values.allSatisfy { !$0.isEmpty })
    }

    @Test func eventsAreTheContracts() {
        #expect(Set(events.keys) == Set(BridgeEvent.allCases.map(\.rawValue)))
        #expect(events.values.allSatisfy { !$0.isEmpty })
    }

    @Test(arguments: BridgeMethod.allCases)
    func methodExamplesReadAndWrite(_ method: BridgeMethod) throws {
        for example in methods[method.rawValue] ?? [] {
            // A parameter that is null may be left out, so nulls do not count there.
            try check(example["params"], as: method.shape.params, "\(method.rawValue) params", nullsCount: false)
            try check(example["result"], as: method.shape.result, "\(method.rawValue) result", nullsCount: true)
        }
    }

    @Test(arguments: BridgeEvent.allCases)
    func eventExamplesReadAndWrite(_ event: BridgeEvent) throws {
        for example in events[event.rawValue] ?? [] {
            try check(example is NSNull ? nil : example, as: event.payload, "\(event.rawValue)", nullsCount: true)
        }
    }

    /// A request reaches its parameters, and each answer is the envelope the screens expect.
    @Test func envelopes() throws {
        let request = try #require(BridgeRequest(#"{"t":"req","id":7,"m":"usage.get","p":{"days":30,"hidden":["openai_api"]}}"#))
        #expect(request.id == 7)
        #expect(BridgeMethod(rawValue: request.method) == .usageGet)
        #expect(try request.parameters(Wire.UsageQuery.self).hidden == ["openai_api"])
        #expect(throws: DecodingError.self) { try request.parameters(Wire.ID.self) }
        #expect(BridgeRequest(#"{"t":"evt","n":"notes.changed"}"#) == nil)
        #expect(BridgeRequest("not json") == nil)

        try expect(BridgeReply.success(7, Wire.Confirmed(confirmed: true)), #"{"t":"res","id":7,"ok":true,"r":{"confirmed":true}}"#)
        try expect(BridgeReply.success(8, nil), #"{"t":"res","id":8,"ok":true}"#)
        try expect(BridgeReply.refusal(9, .unknownMethod), #"{"t":"res","id":9,"ok":false,"e":{"code":"unknown_method"}}"#)
        try expect(BridgeReply.event(.historyChanged, Wire.Revision(revision: 3)), #"{"t":"evt","n":"history.changed","p":{"revision":3}}"#)
        try expect(BridgeReply.event(.usagePricesChanged, nil), #"{"t":"evt","n":"usage.pricesChanged"}"#)
    }

    /// A field without a value is written as null, never left out.
    @Test func resultsWriteNull() throws {
        try expect(BridgeReply.success(1, Wire.Failure(failure: nil)), #"{"t":"res","id":1,"ok":true,"r":{"failure":null}}"#)
    }

    @Test func jsonBooleansAreNotNumbers() throws {
        func json(_ text: String) throws -> Any {
            try JSONSerialization.jsonObject(with: Data(text.utf8))
        }
        let flags = try json("[true, false]")
        let one = try json("[1, false]")
        let zero = try json("[true, 0]")
        let integers = try json("[1, 0, 3]")
        let decimals = try json("[1.0, 0.0, 3.0]")
        #expect(Self.same(flags, flags))
        #expect(!Self.same(flags, one))
        #expect(!Self.same(zero, flags))
        #expect(Self.same(integers, decimals))
    }

    // MARK: Helpers

    private func check(_ example: Any?, as type: (any Wire.Value.Type)?, _ name: String, nullsCount: Bool) throws {
        guard let type else {
            #expect(example == nil, "\(name): the method has none, the example has some")
            return
        }
        let example = try #require(example, "\(name): the example has none")
        func roundTrip<T: Wire.Value>(_ type: T.Type) throws -> Any {
            let data = try JSONSerialization.data(withJSONObject: example, options: .fragmentsAllowed)
            let value = try BridgeJSON.decoder().decode(T.self, from: data)
            return try JSONSerialization.jsonObject(with: BridgeJSON.encoder().encode(value), options: .fragmentsAllowed)
        }
        let written = try roundTrip(type)
        let (expected, got) = nullsCount ? (example, written) : (Self.withoutNulls(example), Self.withoutNulls(written))
        #expect(Self.same(expected, got), "\(name): wrote \(written) for \(example)")
    }

    private static func withoutNulls(_ value: Any) -> Any {
        if let object = value as? [String: Any] { return object.filter { !($0.value is NSNull) }.mapValues(withoutNulls) }
        if let list = value as? [Any] { return list.map(withoutNulls) }
        return value
    }

    /// Whether two JSON values are equal, with 3 and 3.0 the same number.
    private static func same(_ left: Any, _ right: Any) -> Bool {
        switch (left, right) {
        case (let left as [String: Any], let right as [String: Any]):
            return left.count == right.count && left.allSatisfy { key, value in right[key].map { same(value, $0) } ?? false }
        case (let left as [Any], let right as [Any]):
            return left.count == right.count && zip(left, right).allSatisfy(same)
        case (is NSNull, is NSNull): return true
        case (let left as String, let right as String): return left == right
        case (let left as NSNumber, let right as NSNumber):
            let boolean = CFBooleanGetTypeID()
            return (CFGetTypeID(left) == boolean) == (CFGetTypeID(right) == boolean) && left == right
        default: return false
        }
    }

    private func expect(_ written: String?, _ expected: String) throws {
        let written = try #require(written)
        let (left, right) = (try JSONSerialization.jsonObject(with: Data(written.utf8)), try JSONSerialization.jsonObject(with: Data(expected.utf8)))
        #expect(Self.same(left, right), "wrote \(written), not \(expected)")
    }
}
