import Foundation

/// Untrusted component values never use type-erased Foundation objects across actors.
public enum ComponentJSON: Codable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), null, array([Self]), object([String: Self])

    public init(from decoder: Decoder) throws {
        guard decoder.codingPath.count < 36 else { throw StorageError("Component value is too deep.") }
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        // Labels, IDs and schema values dominate component catalogs. Decode
        // text before incurring two type-mismatch errors for each JSON string.
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self), n.isFinite { self = .number(n) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode([String:Self].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
    public subscript(_ key: String) -> Self? { objectValue?[key] }
    public var stringValue: String? { if case .string(let s) = self { s } else { nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var intValue: Int? { if case .number(let n) = self { Int(exactly:n) } else { nil } }
    public var objectValue: [String: Self]? { if case .object(let o) = self { o } else { nil } }
    public var arrayValue: [Self]? { if case .array(let a) = self { a } else { nil } }
    public static func encoding(_ value: some Encodable) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }
}
