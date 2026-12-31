import AidesFormatSupport
import Foundation

/// Exact signed decimal addition and ordering. Limit the exponent and
/// precision used for *analysis* independently of lossless token transport.
struct TableDecimal: Comparable {
    private var negative: Bool
    private var digits: [Int] // least significant digit first, canonical zero = []
    private var scale: Int

    init?(_ text: String) {
        guard text.utf8.count <= 128,
              text.wholeMatch(of: /[+-]?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil else { return nil }
        let parts = text.utf8.split(whereSeparator: { $0 == 69 || $0 == 101 })
        var exponent = 0
        if parts.count == 2 {
            guard let value = Int(String(decoding: parts[1], as: UTF8.self)), (-128...128).contains(value) else {
                return nil
            }
            exponent = value
        }
        negative = text.first == "-"
        let point = parts[0].firstIndex(of: 46)
        scale = (point.map { parts[0].distance(from: $0, to: parts[0].endIndex) - 1 } ?? 0) - exponent
        digits = parts[0].reversed().compactMap { $0 >= 48 ? Int($0 - 48) : nil }
        normalize()
    }

    private mutating func normalize() {
        while digits.last == 0 { digits.removeLast() }
        if digits.isEmpty { negative = false; scale = 0; return }
        let zeros = digits.prefix(while: { $0 == 0 }).count
        digits.removeFirst(zeros)
        scale -= zeros
    }

    private func digit(_ power: Int) -> Int {
        let index = power + scale
        return digits.indices.contains(index) ? digits[index] : 0
    }

    private func smallerMagnitude(than other: Self) -> Bool {
        if digits.isEmpty || other.digits.isEmpty { return digits.isEmpty && !other.digits.isEmpty }
        let top = digits.count - scale, otherTop = other.digits.count - other.scale
        if top != otherTop { return top < otherTop }
        for p in stride(from: top - 1, through: -max(scale, other.scale), by: -1) {
            if digit(p) != other.digit(p) { return digit(p) < other.digit(p) }
        }
        return false
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.negative != rhs.negative { return lhs.negative }
        return lhs.negative ? rhs.smallerMagnitude(than: lhs) : lhs.smallerMagnitude(than: rhs)
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        if lhs.digits.isEmpty { return rhs }
        if rhs.digits.isEmpty { return lhs }
        if lhs.smallerMagnitude(than: rhs) { return rhs + lhs }
        var answer = lhs
        answer.digits = []
        answer.scale = max(lhs.scale, rhs.scale)
        var carry = 0
        let sign = lhs.negative == rhs.negative ? 1 : -1
        for p in -answer.scale..<max(lhs.digits.count - lhs.scale, rhs.digits.count - rhs.scale) {
            let n = lhs.digit(p) + sign * rhs.digit(p) + carry
            answer.digits.append((n + 10) % 10)
            carry = n < 0 ? -1 : n / 10
        }
        if carry > 0 { answer.digits.append(carry) }
        answer.normalize()
        return answer
    }

    var description: String {
        if digits.isEmpty { return "0" }
        var text = negative ? "-" : ""
        for p in stride(from: max(0, digits.count - scale - 1), through: min(0, -scale), by: -1) {
            if p == -1 { text += "." }
            text += String(digit(p))
        }
        return text
    }
}

extension DataTable {
    func statistics() -> (fields: [ComponentJSON], text: String) {
        var fields = [ComponentJSON](), lines = [String]()
        for (index, name) in names.enumerated() {
            let column = rows.map { $0[index] }
            let kinds = Set(column.map(\.kind))
            let type = kinds.count == 1 ? (kinds.first?.rawValue ?? "") : "mixed"
            let nonempty = column.filter { !$0.empty }
            let distinct = Set(column).count
            let empty = column.count - nonempty.count
            var low = "", high = "", sum = ""
            let decimals = nonempty.compactMap { TableDecimal($0.text) }
            if decimals.count == nonempty.count, let first = decimals.first {
                low = decimals.min()?.description ?? ""
                high = decimals.max()?.description ?? ""
                sum = decimals.dropFirst().reduce(first, +).description
            }
            fields.append(.object(["name": .string(name), "type": .string(type), "count": .number(Double(column.count)),
                                   "empty": .number(Double(empty)), "distinct": .number(Double(distinct)),
                                   "min": .string(low), "max": .string(high), "sum": .string(sum)]))
            var line = "\(name) · \(type) · ∅ \(empty) · ≠ \(distinct)"
            if !sum.isEmpty { line += " · \(low)…\(high) · Σ \(sum)" }
            lines.append(line)
        }
        return (fields, lines.joined(separator: "\n"))
    }
}
