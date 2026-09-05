import Foundation
import Testing
@testable import RobotIPC

@Suite("JSON value")
struct JSONValueTests {

    @Test("Every JSON shape survives a round trip")
    func roundTripsEveryShape() throws {
        let value = JSONValue.object([
            "null": .null,
            "bool": .bool(true),
            "int": .int(42),
            "double": .double(3.5),
            "string": .string("hello"),
            "array": .array([.int(1), .string("two"), .null]),
            "nested": .object(["deep": .array([.object(["k": .bool(false)])])]),
        ])

        let data = try RPCCodec.encoder.encode(value)
        let decoded = try RPCCodec.decoder.decode(JSONValue.self, from: data)
        #expect(decoded == value)
    }

    @Test("Integers stay integers rather than becoming doubles")
    func integersDoNotBecomeDoubles() throws {
        // A generation counter re-encoded as 4.0 would break the event cursor, which is the
        // entire reconnect mechanism.
        let data = Data(#"{"generation": 41822}"#.utf8)
        let decoded = try RPCCodec.decoder.decode(JSONValue.self, from: data)
        #expect(decoded["generation"] == .int(41822))

        let reencoded = try RPCCodec.encoder.encode(decoded)
        #expect(String(data: reencoded, encoding: .utf8)?.contains("41822") == true)
        #expect(String(data: reencoded, encoding: .utf8)?.contains("41822.0") == false)
    }

    @Test("Booleans decode as booleans, not as numbers")
    func booleansStayBooleans() throws {
        let decoded = try RPCCodec.decoder.decode(JSONValue.self, from: Data(#"{"a":true,"b":1}"#.utf8))
        #expect(decoded["a"] == .bool(true))
        #expect(decoded["b"] == .int(1))
    }

    @Test("Codable payloads convert in both directions")
    func bridgesToCodablePayloads() throws {
        let params = TaskStartParams(goal: "open the project", allowExternalReasoning: false, dryRun: true)
        let value = try JSONValue(encoding: params)

        #expect(value["goal"] == .string("open the project"))
        #expect(value["allowExternalReasoning"] == .bool(false))

        let decoded = try value.decoded(as: TaskStartParams.self)
        #expect(decoded == params)
    }

    @Test("A bare fragment converts without a top-level object")
    func handlesFragments() throws {
        // JSONEncoder's fragment support has varied across Foundation versions; the boxing in
        // JSONValue exists so a payload that happens to be a bare string cannot break.
        #expect(try JSONValue(encoding: "just a string") == .string("just a string"))
        #expect(try JSONValue(encoding: 7) == .int(7))
        #expect(try JSONValue(encoding: [1, 2, 3]) == .array([.int(1), .int(2), .int(3)]))
    }

    @Test("Accessors read the shapes they claim and refuse the others")
    func accessorsAreTyped() {
        let object = JSONValue.object(["n": .int(3), "s": .string("x"), "f": .double(2.0)])
        #expect(object["n"]?.intValue == 3)
        #expect(object["s"]?.stringValue == "x")
        #expect(object["n"]?.stringValue == nil)
        // An integral double is accepted as an int; a fractional one is not.
        #expect(object["f"]?.intValue == 2)
        #expect(JSONValue.double(2.5).intValue == nil)
        #expect(JSONValue.null.isNull)
    }
}
