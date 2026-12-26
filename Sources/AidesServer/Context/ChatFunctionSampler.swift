import AidesCore
import Foundation

/// The host parses a small arithmetic language once per axis. Only numeric
/// samples and pen-up markers are handed to the chart encoder.
enum ChatFunctionSampler {
    private enum Failure: Error { case invalid }
    private static let limit = 1e12

    static func points(kind: ChatChart.Kind, sampling: ComponentJSON) throws -> [ChatChart.Point] {
        let parametric = kind == .parametric
        guard parametric || kind == .function,
              let fields = sampling.objectValue, fields.count == (parametric ? 5 : 4),
              case let .number(lower) = fields["lower"], case let .number(upper) = fields["upper"],
              abs(lower) <= limit, abs(upper) <= limit, lower < upper,
              let count = fields["count"]?.intValue, (2...ChatChart.maxPoints).contains(count)
        else { throw Failure.invalid }

        let horizontal = parametric ? try Parser.parse(fields["x"], variable: "t") : .variable
        let vertical = try Parser.parse(fields["y"], variable: parametric ? "t" : "x")
        var result = [ChatChart.Point]()
        result.reserveCapacity(count)
        var last: Double?
        var connected = false
        let step = (upper - lower) / Double(count - 1)
        for i in 0..<count {
            if i.isMultiple(of: 64) { try Task.checkCancellation() }
            let t = i == count - 1 ? upper : lower + Double(i) * step
            guard t <= upper, last.map({ t > $0 }) ?? true else { throw Failure.invalid }
            guard let x = horizontal.value(over: Span(t))?.lo, abs(x) <= limit,
                  let y = vertical.value(over: Span(t))?.lo, abs(y) <= limit else {
                last = nil
                continue
            }
            // A pole can lie strictly between two finite samples, including
            // poles with no sign change. Check the entire parameter interval.
            let join = last.map { a in
                horizontal.value(over: Span(a, t)) != nil && vertical.value(over: Span(a, t)) != nil
            } ?? false
            connected = connected || join
            result.append(.init(x: x, y: y, move: !result.isEmpty && !join ? true : nil))
            last = t
        }
        guard connected else { throw Failure.invalid }
        return result
    }

    /// Singleton spans evaluate a sample. Non-singletons conservatively bound
    /// intermediate values. If a domain check is ambiguous, lift the pen.
    private struct Span {
        let lo, hi: Double

        init(_ x: Double) { lo = x; hi = x }
        init(_ a: Double, _ b: Double) { lo = min(a, b); hi = max(a, b) }

        var hasZero: Bool { lo <= 0 && hi >= 0 }

        func containsPhase(_ phase: Double, period: Double) -> Bool {
            let a = (lo - phase) / period
            let b = (hi - phase) / period
            return a.nextDown.rounded(.up) <= b.nextUp.rounded(.down)
        }

        func apply(_ op: Unary) -> Span? {
            switch op {
            case .negate: return Span(-hi, -lo)
            case .abs: return hasZero ? Span(0, max(-lo, hi)) : Span(abs(lo), abs(hi))
            case .sqrt: return lo >= 0 ? Span(sqrt(lo), sqrt(hi)) : nil
            case .log, .ln: return lo > 0 ? Span(log(lo), log(hi)) : nil
            case .exp: return Span(exp(lo), exp(hi))
            case .sin, .cos, .tan:
                guard max(abs(lo), abs(hi)) <= limit else { return nil }
                if op == .tan {
                    guard !containsPhase(.pi / 2, period: .pi) else { return nil }
                    return Span(tan(lo), tan(hi))
                }
                let phase = op == .sin ? Double.pi / 2 : 0
                let endpoints = op == .sin ? Span(sin(lo), sin(hi)) : Span(cos(lo), cos(hi))
                guard lo != hi else { return endpoints }
                return Span(containsPhase(phase + .pi, period: 2 * .pi) ? -1 : endpoints.lo,
                            containsPhase(phase, period: 2 * .pi) ? 1 : endpoints.hi)
            }
        }

        func combine(_ op: Binary, _ rhs: Span) -> Span? {
            switch op {
            case .add: return Span(lo + rhs.lo, hi + rhs.hi)
            case .subtract: return Span(lo - rhs.hi, hi - rhs.lo)
            case .multiply: return corners(rhs, *)
            case .divide: return rhs.hasZero ? nil : corners(rhs, /)
            case .power:
                if hasZero && rhs.lo <= 0 { return nil }
                if lo < 0 && (rhs.lo != rhs.hi || rhs.lo.rounded() != rhs.lo) { return nil }
                let bounds = corners(rhs, pow)
                return hasZero ? Span(min(0, bounds.lo), max(0, bounds.hi)) : bounds
            }
        }

        private func corners(_ rhs: Span, _ f: (Double, Double) -> Double) -> Span {
            let a = f(lo, rhs.lo)
            if lo == hi && rhs.lo == rhs.hi { return Span(a) }
            let b = f(lo, rhs.hi), c = f(hi, rhs.lo), d = f(hi, rhs.hi)
            return Span(min(a, b, c, d), max(a, b, c, d))
        }
    }

    private enum Unary: String {
        case negate = "-", abs, sqrt, log, ln, exp, sin, cos, tan
    }

    private enum Binary: Character {
        case add = "+", subtract = "-", multiply = "*", divide = "/", power = "^"

        var precedence: Int {
            switch self {
            case .add, .subtract: 1
            case .multiply, .divide: 2
            case .power: 3
            }
        }
    }

    private indirect enum Expression {
        case constant(Double), variable, unary(Unary, Expression), binary(Binary, Expression, Expression)

        func value(over t: Span) -> Span? {
            let result: Span?
            switch self {
            case .variable: return t
            case .constant(let n): return Span(n)
            case .unary(let op, let child):
                result = child.value(over: t)?.apply(op)
            case .binary(let op, let lhs, let rhs):
                guard let a = lhs.value(over: t), let b = rhs.value(over: t) else { return nil }
                result = a.combine(op, b)
            }
            guard let result, result.lo.isFinite, result.hi.isFinite else { return nil }
            return result
        }
    }

    private struct Parser {
        var rest: Substring
        let variable: String
        var budget = 96

        static func parse(_ value: ComponentJSON?, variable: String) throws -> Expression {
            guard let text = value?.stringValue, text.utf8.count <= 512, text.utf8.allSatisfy({ $0 < 128 })
            else { throw Failure.invalid }
            var parser = Parser(rest: text[...], variable: variable)
            let expression = try parser.expression(depth: 0)
            guard parser.rest.isEmpty else { throw Failure.invalid }
            return expression
        }

        mutating func skipSpaces() {
            rest = rest.drop(while: \.isWhitespace)
        }

        mutating func expression(minimum: Int = 1, depth: Int) throws -> Expression {
            guard depth < 24, budget > 0 else { throw Failure.invalid }
            budget -= 1
            skipSpaces()
            var lhs: Expression
            if rest.first == "-" || rest.first == "+" {
                let negative = rest.removeFirst() == "-"
                let child = try expression(minimum: Binary.power.precedence, depth: depth + 1)
                lhs = negative ? .unary(.negate, child) : child
            } else if rest.first == "(" || rest.first?.isLetter == true {
                let name = rest.prefix(while: \.isLetter)
                rest = rest.dropFirst(name.count)
                switch name {
                case variable[...]: lhs = .variable
                case "pi": lhs = .constant(.pi)
                case "e": lhs = .constant(exp(1.0))
                default:
                    skipSpaces()
                    guard rest.popFirst() == "(" else { throw Failure.invalid }
                    let inner = try expression(depth: depth + 1)
                    guard rest.popFirst() == ")" else { throw Failure.invalid }
                    if name.isEmpty { lhs = inner }
                    else if let op = Unary(rawValue: String(name)) { lhs = .unary(op, inner) }
                    else { throw Failure.invalid }
                }
            } else {
                guard let token = rest.prefixMatch(of: /(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/),
                      let number = Double(token.output), abs(number) <= limit else { throw Failure.invalid }
                rest = rest[token.range.upperBound...]
                lhs = .constant(number)
            }
            skipSpaces()
            while let ch = rest.first, let op = Binary(rawValue: ch), op.precedence >= minimum {
                rest.removeFirst()
                let rhs = try expression(minimum: op.precedence + (op == .power ? 0 : 1), depth: depth + 1)
                lhs = .binary(op, lhs, rhs)
            }
            return lhs
        }
    }
}
