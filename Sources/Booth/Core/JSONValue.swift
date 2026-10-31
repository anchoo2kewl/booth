import Foundation

/// Any JSON value, for settings a mode keeps without the shared model knowing their shape
/// (per-mode documents, effect-segment parameters, source metadata).
enum JSONValue: Codable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case let .bool(b): try c.encode(b)
        case let .number(n): try c.encode(n)
        case let .string(s): try c.encode(s)
        case let .array(a): try c.encode(a)
        case let .object(o): try c.encode(o)
        }
    }

    var double: Double? { if case let .number(n) = self { return n }; return nil }
    var string: String? { if case let .string(s) = self { return s }; return nil }
    var bool: Bool? { if case let .bool(b) = self { return b }; return nil }
    var array: [JSONValue]? { if case let .array(a) = self { return a }; return nil }
    var object: [String: JSONValue]? { if case let .object(o) = self { return o }; return nil }

    /// Round-trip any Codable value through JSON.
    init<T: Encodable>(encoding value: T) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(self))
    }

    /// From a JSONSerialization object (what MCP arguments arrive as).
    init(decodingJSONObject obj: Any) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: obj, options: [.fragmentsAllowed]))
    }
}

extension JSONValue {
    /// Three-way merge: `mine` and `theirs` were both made from `base`. A value only one side changed keeps that
    /// change; a value both changed differently takes `mine`. Objects merge key by key. Arrays whose elements are
    /// objects carrying an "id" (else "n") merge element by element: `mine`'s order, then elements only `theirs`
    /// added; an element one side deleted stays deleted unless the other side changed it. Returns nil for "absent".
    static func merge3(base: JSONValue?, mine: JSONValue?, theirs: JSONValue?) -> JSONValue? {
        if mine == base { return theirs }
        if theirs == base || theirs == mine { return mine }
        // Deleted on this side, changed on the other: the change wins.
        if mine == nil { return theirs }
        switch (mine, theirs) {
        case let (.object(m)?, .object(t)?):
            let b = base?.object ?? [:]
            var out: [String: JSONValue] = [:]
            for k in Set(m.keys).union(t.keys).union(b.keys) {
                if let v = merge3(base: b[k], mine: m[k], theirs: t[k]) { out[k] = v }
            }
            return .object(out)
        case let (.array(m)?, .array(t)?):
            let b = base?.array ?? []
            guard let key = elementKey(m + t + b) else { return mine }
            func index(_ a: [JSONValue]) -> [JSONValue: JSONValue] {
                var d: [JSONValue: JSONValue] = [:]
                for e in a { if let k = e.object?[key], d[k] == nil { d[k] = e } }
                return d
            }
            let bi = index(b), mi = index(m), ti = index(t)
            var ids: [JSONValue] = []
            var seen = Set<JSONValue>()
            for e in m { if let k = e.object?[key], seen.insert(k).inserted { ids.append(k) } }
            for e in t { if let k = e.object?[key], bi[k] == nil, seen.insert(k).inserted { ids.append(k) } }
            // Elements mine deleted but theirs changed come back at theirs' position relative order (appended).
            for e in t { if let k = e.object?[key], bi[k] != nil, mi[k] == nil, ti[k] != bi[k], seen.insert(k).inserted { ids.append(k) } }
            return .array(ids.compactMap { merge3(base: bi[$0], mine: mi[$0], theirs: ti[$0]) })
        default:
            return mine
        }
    }

    /// "id" or "n" when every element is an object carrying it.
    private static func elementKey(_ a: [JSONValue]) -> String? {
        guard !a.isEmpty else { return nil }
        for k in ["id", "n"] where a.allSatisfy({ $0.object?[k] != nil }) { return k }
        return nil
    }
}
