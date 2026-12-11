// A plain JSON value for the `scene` element. The scene vocabulary is parsed strictly from this
// (unknown key anywhere => invalid scene => fallback), which `Decodable` structs can't express.

import Foundation

/// An untyped JSON value. Objects are unordered: callers that need an order sort keys (spec Q1).
enum SceneJSON: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([SceneJSON])
    case object([String: SceneJSON])

    var objectValue: [String: SceneJSON]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var arrayValue: [SceneJSON]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Numbers, and booleans as 1/0 (vars store booleans as numbers).
    var numberValue: Double? {
        switch self {
        case .number(let n): return n.isFinite ? n : nil
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    /// Parses JSON bytes. Used by the harness and tests; the SDUI path decodes through `Decodable`.
    static func parse(_ data: Data) -> SceneJSON? {
        try? JSONDecoder().decode(SceneJSON.self, from: data)
    }

    /// Re-encodes to JSON bytes, so an `emit` payload can be decoded as an SDUI action.
    func encoded() -> Data? {
        // Sorted at every depth: a canonical encoding, so it can key a cache (JSONEncoder alone emits hash order).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

extension SceneJSON: Codable {
    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: AnyKey.self) {
            var out: [String: SceneJSON] = [:]
            for key in keyed.allKeys {
                out[key.stringValue] = try keyed.decode(SceneJSON.self, forKey: key)
            }
            self = .object(out)
            return
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var out: [SceneJSON] = []
            while !unkeyed.isAtEnd {
                out.append(try unkeyed.decode(SceneJSON.self))
            }
            self = .array(out)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let b = try? single.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? single.decode(Double.self) {
            self = .number(n)
        } else {
            self = .string(try single.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .null:
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        case .bool(let b):
            var c = encoder.singleValueContainer()
            try c.encode(b)
        case .number(let n):
            var c = encoder.singleValueContainer()
            try c.encode(n)
        case .string(let s):
            var c = encoder.singleValueContainer()
            try c.encode(s)
        case .array(let a):
            var c = encoder.unkeyedContainer()
            for v in a { try c.encode(v) }
        case .object(let o):
            var c = encoder.container(keyedBy: AnyKey.self)
            for key in o.keys.sorted() {
                if let value = o[key] { try c.encode(value, forKey: AnyKey(stringValue: key)) }
            }
        }
    }
}
