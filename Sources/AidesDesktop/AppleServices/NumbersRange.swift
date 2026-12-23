import AidesCore
import Foundation

struct NumbersAddress: Hashable, Sendable {
    let column: Int
    let row: Int

    init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }

    init(_ raw: String) throws {
        let prefix = raw.utf8.prefix { (65...90).contains($0) }
        let digits = raw.utf8.dropFirst(prefix.count)
        guard (1...3).contains(prefix.count), (1...6).contains(digits.count),
              digits.first != 48, digits.allSatisfy({ (48...57).contains($0) }) else { throw AppleFailure.invalid }
        column = prefix.reduce(0) { 26 * $0 + Int($1) - 64 }
        row = digits.reduce(0) { 10 * $0 + Int($1) - 48 }
    }

    var a1: String {
        var n = column, result = ""
        while n > 0 {
            n -= 1
            result = String(UnicodeScalar(65 + n % 26)!) + result
            n /= 26
        }
        return result + String(row)
    }
}

struct NumbersRange: Sendable, Equatable {
    let first: NumbersAddress
    let last: NumbersAddress

    init(_ raw: String) throws {
        let ends = raw.components(separatedBy: ":")
        guard (1...2).contains(ends.count) else { throw AppleFailure.invalid }
        first = try NumbersAddress(ends[0])
        last = try NumbersAddress(ends[ends.count - 1])
        guard contains(first) else { throw AppleFailure.invalid }
        guard count <= 128 else { throw AppleFailure.tooLarge }
    }

    var width: Int { last.column - first.column + 1 }
    var count: Int { width * (last.row - first.row + 1) }
    var a1: String { first == last ? first.a1 : first.a1 + ":" + last.a1 }

    var addresses: [NumbersAddress] {
        (first.row...last.row).flatMap { row in
            (first.column...last.column).map { NumbersAddress(column: $0, row: row) }
        }
    }

    func contains(_ point: NumbersAddress) -> Bool {
        first.column <= point.column && point.column <= last.column && first.row <= point.row && point.row <= last.row
    }
}

/// The generic AE gate checks vocabulary and nesting. Independently parse the
/// expression here so every dependency, including range interiors, is known.
/// Never evaluate untrusted expressions in the host.
struct NumbersFormula: Sendable {
    let address: NumbersAddress
    let expression: String
    let references: Set<NumbersAddress>

    init(address: String, expression: String, range: NumbersRange) throws {
        self.address = try NumbersAddress(address)
        self.expression = expression
        guard range.contains(self.address), expression.utf8.allSatisfy({ $0 < 128 }) else { throw AppleFailure.invalid }
        _ = try AutomationSession.formula(expression)
        var parser = FormulaParser(rest: expression.uppercased().dropFirst(), scope: range)
        try parser.expression()
        guard parser.rest.isEmpty, !parser.references.contains(self.address) else { throw AppleFailure.invalid }
        references = parser.references
    }

    static func normalizedOperators(_ raw: String) -> String {
        // Numbers may substitute mathematical glyphs for operator keys.
        raw.replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/").replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "≤", with: "<=").replacingOccurrences(of: "≥", with: ">=")
            .replacingOccurrences(of: "≠", with: "<>")
    }

    func matches(_ raw: String) -> Bool {
        Self.normalizedOperators(raw).uppercased().filter { !$0.isWhitespace } == expression.uppercased().filter { !$0.isWhitespace }
    }
}

private struct FormulaParser {
    var rest: Substring
    let scope: NumbersRange
    var references = Set<NumbersAddress>()

    mutating func consume(_ character: Character) -> Bool {
        while rest.first == " " { rest.removeFirst() }
        guard rest.first == character else { return false }
        rest.removeFirst()
        return true
    }

    mutating func expression() throws {
        repeat {
            if !consume("-") { _ = consume("+") }
            if consume("(") {
                try expression()
                guard consume(")") else { throw AppleFailure.invalid }
            } else if rest.first?.isNumber == true {
                rest = rest.drop(while: \.isNumber)
                if consume(".") {
                    guard rest.first?.isNumber == true else { throw AppleFailure.invalid }
                    rest = rest.drop(while: \.isNumber)
                }
            } else {
                let token = rest.prefix { $0.isLetter || $0.isNumber || $0 == "$" }
                guard !token.isEmpty else { throw AppleFailure.invalid }
                rest = rest.dropFirst(token.count)
                if consume("(") {
                    let arity: ClosedRange<Int>
                    switch token {
                    case "SUM", "MIN", "MAX", "COUNT", "AVERAGE", "PRODUCT": arity = 1...64
                    case "ABS": arity = 1...1
                    case "ROUND": arity = 2...2
                    case "IF": arity = 2...3
                    default: throw AppleFailure.invalid
                    }
                    var count = 0
                    repeat {
                        try expression()
                        count += 1
                    } while consume(",") || consume(";")
                    guard arity.contains(count), consume(")") else { throw AppleFailure.invalid }
                } else {
                    var span = String(token)
                    if consume(":") {
                        while rest.first == " " { rest.removeFirst() }
                        let end = rest.prefix { $0.isLetter || $0.isNumber || $0 == "$" }
                        rest = rest.dropFirst(end.count)
                        span += ":" + end
                    }
                    let range = try NumbersRange(span.filter { $0 != "$" })
                    guard scope.contains(range.first), scope.contains(range.last) else { throw AppleFailure.unauthorized }
                    references.formUnion(range.addresses)
                }
            }
            _ = consume("%")
            if consume("<") {
                if !consume("=") { _ = consume(">") }
            } else if consume(">") {
                _ = consume("=")
            } else if !["+", "-", "*", "/", "^", "="].contains(where: { consume($0) }) {
                break
            }
        } while true
    }
}
