import AidesCore
import Foundation

enum NumbersValue: Equatable, Hashable, Sendable {
    case empty, text(String), number(Double), date(Date), boolean(Bool)

    init(_ reply: AEReply) throws {
        if reply.isMissing { self = .empty }
        else if let flag = try? reply.bool() { self = .boolean(flag) }
        else if let number = try? reply.double() { self = .number(number) }
        else if let date = try? reply.date() { self = .date(date) }
        else { self = .text(try reply.text()) }
    }

    init(kind: String, raw: String) throws {
        guard (1...8192).contains(raw.utf8.count) else { throw AppleFailure.invalid }
        switch kind {
        case "text":
            guard !raw.utf8.contains(0), !Self.risky(raw) else { throw AppleFailure.invalid }
            self = .text(raw)
        case "date":
            guard raw.utf8.count == 20, let value = ISO8601DateFormatter().date(from: raw),
                  value.timeIntervalSince1970 >= -2_082_844_800, value.ISO8601Format() == raw else {
                throw AppleFailure.invalid
            }
            self = .date(value)
        case "boolean":
            guard let flag = Bool(raw) else { throw AppleFailure.invalid }
            self = .boolean(flag)
        case "number":
            guard raw.utf8.count <= 80,
                  raw.wholeMatch(of: /-?(0|[1-9][0-9]*)(\.[0-9]+)?/) != nil,
                  raw.filter(\.isNumber).drop(while: { $0 == "0" }).count <= 15,
                  let number = Double(raw), number.isFinite else { throw AppleFailure.invalid }
            self = .number(number)
        default: throw AppleFailure.invalid
        }
    }

    static func risky(_ raw: String) -> Bool {
        let clean = raw.precomposedStringWithCompatibilityMapping.unicodeScalars.drop(while: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
                || $0.properties.isDefaultIgnorableCodePoint
        })
        return clean.first.map { "=+-@−".unicodeScalars.contains($0) } == true
            || raw.first.map { ["\t", "\r", "\n", "\r\n"].contains($0) } == true
    }

    var kind: String {
        switch self {
        case .empty: "empty"
        case .text: "text"
        case .number: "number"
        case .date: "date"
        case .boolean: "boolean"
        }
    }

    var raw: String {
        switch self {
        case .empty: ""
        case let .text(v): v
        case let .number(v): String(v)
        case let .date(v): v.ISO8601Format()
        case let .boolean(v): String(v)
        }
    }

    func literal() throws -> AEValue {
        switch self {
        case .empty: throw AppleFailure.invalid
        case let .text(v): return .text(v)
        case let .number(v): return .number(v)
        case let .date(v): return .date(v)
        case let .boolean(v): return .boolean(v)
        }
    }
}

struct NumbersCell: Sendable, Equatable {
    let address: NumbersAddress
    let value: NumbersValue
    let formula: String
    let display: String

    var json: ComponentJSON {
        .object(["address": .string(address.a1), "kind": .string(value.kind), "value": .string(value.raw),
                 "formula": .string(formula), "display": .string(display)])
    }

    static func csv(_ cells: [Self], range: NumbersRange) throws -> Data {
        guard cells.map(\.address) == range.addresses else { throw AppleFailure.conflict }
        var result = ""
        for (index, cell) in cells.enumerated() {
            let displayed = cell.display
            let safeNumber = displayed.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?/) != nil && cell.value.kind == "number"
            let escape = !safeNumber && NumbersValue.risky(displayed)
            let quoted = displayed.replacingOccurrences(of: "\"", with: "\"\"")
            result += "\"" + (escape ? "'" : "") + quoted + "\""
            result += (index + 1) % range.width == 0 ? "\r\n" : ","
        }
        return Data(result.utf8)
    }
}
