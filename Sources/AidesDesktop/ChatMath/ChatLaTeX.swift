import Foundation

/// A non-expanding, deliberately small grammar. Nothing is evaluated and a
/// partial parse is never rendered as if it were the complete expression.
indirect enum ChatLaTeX: Equatable {
    case row([ChatLaTeX])
    case token(String, Face)
    case space
    case fraction(ChatLaTeX, ChatLaTeX)
    case radical(ChatLaTeX)
    case scripts(ChatLaTeX, lower: ChatLaTeX?, upper: ChatLaTeX?)
    case grid(String, [[ChatLaTeX]])

    enum Face { case variable, text, large, binary }
    static let byteLimit = 4096

    init?(_ latex: String) {
        guard latex.utf8.count <= Self.byteLimit else { return nil }
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        var input = trimmed[...]
        for (start, end) in [("$$", "$$"), ("$", "$"), (#"\("#, #"\)"#), (#"\["#, #"\]"#)]
        where input.hasPrefix(start) && input.hasSuffix(end) {
            input = input.dropFirst(start.count).dropLast(end.count)
            break
        }
        guard !input.isEmpty, !input.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0)
        }) else { return nil }
        var parser = Parser(chars: Array(input))
        guard let result = try? parser.row(depth: 0), parser.next == nil, result != .row([]) else { return nil }
        self = result
    }

    var alternative: String {
        switch self {
        case .row(let nodes): nodes.map(\.alternative).joined()
        case .token(let glyph, let face): face == .binary ? " \(glyph) " : glyph
        case .space: " "
        case .fraction(let numerator, let denominator): "(\(numerator.alternative)) / (\(denominator.alternative))"
        case .radical(let value): "√(\(value.alternative))"
        case .scripts(let base, let lower, let upper):
            base.alternative + (lower.map { "_(\($0.alternative))" } ?? "") + (upper.map { "^(\($0.alternative))" } ?? "")
        case .grid(let kind, let rows):
            rows.map { row in
                row.map(\.alternative).joined(separator: kind.hasPrefix("align") ? "" : ", ")
            }.joined(separator: "\n")
        }
    }

    private enum Invalid: Error { case expression }

    private struct Parser {
        let chars: [Character]
        var index = 0
        var remaining = 768
        var next: Character? { index < chars.count ? chars[index] : nil }

        mutating func consume(_ c: Character) -> Bool {
            guard next == c else { return false }
            index += 1
            return true
        }

        mutating func skipSpaces() {
            while next?.isWhitespace == true { index += 1 }
        }

        mutating func row(depth: Int) throws -> ChatLaTeX {
            var nodes: [ChatLaTeX] = []
            while true {
                skipSpaces()
                guard let c = next, c != "}", c != "&" else { break }
                if c == "\\", chars[index...].starts(with: "\\\\") || chars[index...].starts(with: "\\end{") { break }
                var base = try atom(depth: depth)
                skipSpaces()
                var lower, upper: ChatLaTeX?
                while next == "^" || next == "_" {
                    if consume("^") {
                        guard upper == nil else { throw Invalid.expression }
                        upper = try atom(depth: depth + 1)
                    } else {
                        guard consume("_"), lower == nil else { throw Invalid.expression }
                        lower = try atom(depth: depth + 1)
                    }
                    skipSpaces()
                }
                if lower != nil || upper != nil { base = .scripts(base, lower: lower, upper: upper) }
                nodes.append(base)
            }
            return .row(nodes)
        }

        mutating func atom(depth: Int) throws -> ChatLaTeX {
            skipSpaces()
            guard depth < 18, remaining > 0, let c = next else { throw Invalid.expression }
            remaining -= 1
            index += 1
            if c == "{" {
                let contents = try row(depth: depth + 1)
                guard consume("}") else { throw Invalid.expression }
                return contents
            }
            guard !"^_}&#$%".contains(c) else { throw Invalid.expression }
            if c != "\\" {
                if "=+-*/<>≤≥≠≈±×÷→".contains(c) { return .token(c == "-" ? "−" : String(c), .binary) }
                return .token(String(c), c.isLetter && c.isASCII ? .variable : .text)
            }

            let start = index
            while let letter = next, letter.isASCII && letter.isLetter { index += 1 }
            if index == start {
                guard let escaped = next else { throw Invalid.expression }
                index += 1
                if ",;:! ".contains(escaped) { return .space }
                guard "{}#$%&_".contains(escaped) else { throw Invalid.expression }
                return .token(String(escaped), .text)
            }
            let command = String(chars[start..<index])
            switch command {
            case "frac", "dfrac", "tfrac": return try .fraction(atom(depth: depth + 1), atom(depth: depth + 1))
            case "sqrt": return try .radical(atom(depth: depth + 1))
            case "begin": return try grid(depth: depth + 1)
            case "text", "mathrm", "operatorname": return .token(try literal(), .text)
            case "left", "right":
                skipSpaces()
                guard let delimiter = next, "()[]|".contains(delimiter) else { throw Invalid.expression }
                index += 1
                return .token(String(delimiter), .text)
            case "quad", "qquad": return .space
            case "sin", "cos", "tan", "arcsin", "arccos", "arctan", "log", "ln", "exp", "max", "min", "lim", "det":
                return .token(command, .text)
            default:
                guard let symbol = Self.symbols[command] else { throw Invalid.expression }
                if ["∑", "∏", "∫", "∮", "∬", "∭"].contains(symbol) { return .token(symbol, .large) }
                return .token(symbol, "≤≥≠≈±×÷·→←⇒⇔∈∉∪∩≡".contains(symbol) ? .binary : .text)
            }
        }

        mutating func literal() throws -> String {
            skipSpaces()
            guard consume("{") else { throw Invalid.expression }
            let start = index
            while let c = next, !"}{\\\n".contains(c) { index += 1 }
            guard index > start, index - start <= 128, consume("}") else { throw Invalid.expression }
            return String(chars[start..<(index - 1)])
        }

        mutating func grid(depth: Int) throws -> ChatLaTeX {
            let name = try literal()
            guard ["aligned", "align", "align*", "matrix", "pmatrix", "bmatrix", "vmatrix", "cases"].contains(name)
            else { throw Invalid.expression }
            var rows: [[ChatLaTeX]] = []
            var cells: [ChatLaTeX] = []
            while rows.count < 24 && cells.count < 16 {
                cells.append(try row(depth: depth))
                if consume("&") { continue }
                rows.append(cells)
                cells = []
                guard consume("\\") else { throw Invalid.expression }
                if consume("\\") {
                    skipSpaces()
                    if !chars[index...].starts(with: "\\end{") { continue }
                    index += 1
                }
                guard consume("e"), consume("n"), consume("d"), try literal() == name else { throw Invalid.expression }
                return .grid(name, rows)
            }
            throw Invalid.expression
        }

        static let symbols: [String: String] = [
            "alpha":"α", "beta":"β", "gamma":"γ", "delta":"δ", "epsilon":"ϵ", "varepsilon":"ε", "zeta":"ζ",
            "eta":"η", "theta":"θ", "vartheta":"ϑ", "iota":"ι", "kappa":"κ", "lambda":"λ", "mu":"μ", "nu":"ν",
            "xi":"ξ", "pi":"π", "rho":"ρ", "sigma":"σ", "tau":"τ", "upsilon":"υ", "phi":"ϕ", "varphi":"φ",
            "chi":"χ", "psi":"ψ", "omega":"ω", "Gamma":"Γ", "Delta":"Δ", "Theta":"Θ", "Lambda":"Λ",
            "Xi":"Ξ", "Pi":"Π", "Sigma":"Σ", "Upsilon":"Υ", "Phi":"Φ", "Psi":"Ψ", "Omega":"Ω",
            "sum":"∑", "prod":"∏", "int":"∫", "oint":"∮", "iint":"∬", "iiint":"∭", "partial":"∂",
            "nabla":"∇", "infty":"∞", "pm":"±", "cdot":"·", "times":"×", "div":"÷", "approx":"≈",
            "le":"≤", "leq":"≤", "ge":"≥", "geq":"≥", "ne":"≠", "neq":"≠", "equiv":"≡", "in":"∈",
            "notin":"∉", "cup":"∪", "cap":"∩", "forall":"∀", "exists":"∃", "emptyset":"∅",
            "to":"→", "rightarrow":"→", "leftarrow":"←", "Rightarrow":"⇒", "Leftrightarrow":"⇔",
            "dots":"…", "ldots":"…", "cdots":"⋯", "vdots":"⋮", "ddots":"⋱", "ell":"ℓ", "hbar":"ℏ"
        ]
    }
}
