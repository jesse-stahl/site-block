import Foundation

/// A Firestore REST `Value`, limited to the kinds SiteBlock reads and writes. nell's Firestore is reached over
/// plain REST (no Firebase SDK), so documents arrive as this JSON shape.
public indirect enum FirestoreValue: Equatable, Sendable {
    case string(String)
    case integer(Int64)
    case double(Double)
    case bool(Bool)
    case null
    case timestamp(String)
    case array([FirestoreValue])
    case map([String: FirestoreValue])

    /// The REST JSON form, e.g. `{"integerValue": "42"}` (integers travel as strings).
    public var json: [String: Any] {
        switch self {
        case .string(let s): return ["stringValue": s]
        case .integer(let i): return ["integerValue": String(i)]
        case .double(let d): return ["doubleValue": d]
        case .bool(let b): return ["booleanValue": b]
        case .null: return ["nullValue": NSNull()]
        case .timestamp(let t): return ["timestampValue": t]
        case .array(let values): return ["arrayValue": ["values": values.map(\.json)]]
        case .map(let fields): return ["mapValue": ["fields": fields.mapValues(\.json)]]
        }
    }

    /// Parses the REST JSON form. Kinds SiteBlock doesn't use (geo points, references, bytes) give nil.
    public init?(json: Any) {
        guard let dict = json as? [String: Any] else { return nil }
        if let s = dict["stringValue"] as? String {
            self = .string(s)
        } else if let raw = dict["integerValue"] {
            guard let i = (raw as? String).flatMap({ Int64($0) }) ?? (raw as? NSNumber)?.int64Value else { return nil }
            self = .integer(i)
        } else if let n = dict["doubleValue"] as? NSNumber {
            self = .double(n.doubleValue)
        } else if let b = dict["booleanValue"] as? Bool {
            self = .bool(b)
        } else if dict["nullValue"] != nil {
            self = .null
        } else if let t = dict["timestampValue"] as? String {
            self = .timestamp(t)
        } else if let a = dict["arrayValue"] as? [String: Any] {
            var values: [FirestoreValue] = []
            for item in a["values"] as? [Any] ?? [] {
                guard let value = FirestoreValue(json: item) else { return nil }
                values.append(value)
            }
            self = .array(values)
        } else if let m = dict["mapValue"] as? [String: Any] {
            self = .map(FirestoreFields.parse(m["fields"]))
        } else {
            return nil
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s } else { return nil }
    }

    /// Integers, and doubles that hold a whole number (nell's Admin SDK writes JS numbers either way).
    public var int64Value: Int64? {
        switch self {
        case .integer(let i): return i
        case .double(let d): return d.rounded() == d && abs(d) < 9.0e15 ? Int64(d) : nil
        default: return nil
        }
    }

    public var arrayValue: [FirestoreValue]? {
        if case .array(let a) = self { return a } else { return nil }
    }

    public var mapValue: [String: FirestoreValue]? {
        if case .map(let m) = self { return m } else { return nil }
    }
}

public enum FirestoreFields {
    /// A document's `fields`. Fields of a kind SiteBlock doesn't use are skipped, never guessed.
    public static func parse(_ json: Any?) -> [String: FirestoreValue] {
        guard let raw = json as? [String: Any] else { return [:] }
        var out: [String: FirestoreValue] = [:]
        for (key, item) in raw {
            if let value = FirestoreValue(json: item) { out[key] = value }
        }
        return out
    }

    public static func json(_ fields: [String: FirestoreValue]) -> [String: Any] {
        fields.mapValues(\.json)
    }
}
