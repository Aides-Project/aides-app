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
    case accent(Accent, ChatLaTeX)
    case delimited(String, ChatLaTeX, String)
    case styled(display: Bool, ChatLaTeX)
    case limits(Bool, ChatLaTeX)

    enum Accent: String { case bar, overline, hat, vec }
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
        case .accent(let kind, let value): "\(kind.rawValue)(\(value.alternative))"
        case .delimited(let left, let value, let right): left + value.alternative + right
        case .styled(_, let value), .limits(_, let value): value.alternative
        case .scripts(let base, let lower, let upper):
            base.alternative + (lower.map { "_(\($0.alternative))" } ?? "") + (upper.map { "^(\($0.alternative))" } ?? "")
        case .grid(let kind, let rows):
            rows.map { row in
                row.map(\.alternative).joined(separator: kind.hasPrefix("align") ? "" : ", ")
            }.joined(separator: "\n")
        }
    }

    private var isOperator: Bool {
        switch self {
        case .token(let name, let face): face == .large || ["lim", "max", "min"].contains(name)
        case .limits: true
        default: false
        }
    }

    /// Localize only recognized mathematical operators. A variable or a TeX
    /// literal must never be passed to the app catalog as a lookup key.
    private static func spokenSymbol(_ symbol: String, face: Face, language: AppLanguage) -> String? {
        switch symbol {
        case "∑": L10n.text("sum", id: "math.sum", language: language)
        case "∏": L10n.text("product", id: "math.product", language: language)
        case "lim": L10n.text("limit", id: "math.limit", language: language)
        case "∫": L10n.text("integral", id: "math.integral", language: language)
        case "∮": L10n.text("contour integral", id: "math.contourIntegral", language: language)
        case "∬": L10n.text("double integral", id: "math.doubleIntegral", language: language)
        case "∭": L10n.text("triple integral", id: "math.tripleIntegral", language: language)
        case "=": L10n.text("equals", id: "math.equals", language: language)
        case "≈": L10n.text("approximately equals", id: "math.approximatelyEquals", language: language)
        case "→": L10n.text("approaches", id: "math.approaches", language: language)
        case "+": L10n.text("plus", id: "math.plus", language: language)
        case "−" where face == .text: L10n.text("negative", id: "math.negative", language: language)
        case "−": L10n.text("minus", id: "math.minus", language: language)
        default: nil
        }
    }

    /// Describe the mathematical structure independently of the visual placement
    /// of scripts. Copying and searching always use the original TeX instead.
    func spoken(language: AppLanguage) -> String {
        func read(_ value: ChatLaTeX) -> String { value.spoken(language: language) }
        func spaced(_ phrase: String) -> String { " " + phrase + " " }
        switch self {
        case .row(let nodes):
            return nodes.map(read).joined().trimmingCharacters(in: .whitespaces)
        case .space:
            return " "
        case .token(let symbol, let face):
            if let name = Self.spokenSymbol(symbol, face: face, language: language) { return spaced(name) }
            return face == .binary ? spaced(symbol) : symbol
        case .limits(_, let value), .styled(_, let value):
            return read(value)
        case .accent(let kind, let value):
            let expression = read(value)
            switch kind {
            case .bar: return spaced(L10n.text("mean of \(expression)", id: "math.mean", language: language))
            case .overline: return spaced(L10n.text("overline \(expression)", id: "math.overline", language: language))
            case .hat: return spaced(L10n.text("\(expression) hat", id: "math.hat", language: language))
            case .vec: return spaced(L10n.text("vector \(expression)", id: "math.vector", language: language))
            }
        case .delimited(let left, let value, let right):
            let expression = read(value)
            if left == "‖" && right == "‖" {
                return spaced(L10n.text("norm of \(expression)", id: "math.norm", language: language))
            }
            if left == "|" && right == "|" {
                return spaced(L10n.text("absolute value of \(expression)", id: "math.absolute", language: language))
            }
            return left + expression + right
        case .fraction(let top, let bottom):
            return spaced(L10n.text("fraction, numerator \(read(top)), denominator \(read(bottom)), end fraction",
                                    id: "math.fraction", language: language))
        case .radical(let value):
            return spaced(L10n.text("square root of \(read(value)), end root", id: "math.squareRoot", language: language))
        case .scripts(let base, let lower, let upper):
            let expression = read(base)
            let phrase: String
            switch (lower.map(read), upper.map(read)) {
            case let (low?, high?):
                phrase = base.isOperator
                    ? L10n.text("\(expression) lower limit \(low), upper limit \(high),", id: "math.limits", language: language)
                    : L10n.text("\(expression) subscript \(low), superscript \(high),", id: "math.scripts", language: language)
            case let (low?, nil):
                phrase = base.isOperator
                    ? L10n.text("\(expression) lower limit \(low),", id: "math.lowerLimit", language: language)
                    : L10n.text("\(expression) subscript \(low),", id: "math.subscript", language: language)
            case let (nil, high?):
                phrase = base.isOperator
                    ? L10n.text("\(expression) upper limit \(high),", id: "math.upperLimit", language: language)
                    : L10n.text("\(expression) superscript \(high),", id: "math.superscript", language: language)
            case (nil, nil):
                phrase = expression
            }
            return phrase + " "
        case .grid(let name, let rows):
            let lines = rows.map { row in
                let cells = row.map(read)
                return cells.dropFirst().reduce(cells.first ?? "") { earlier, cell in
                    L10n.text("\(earlier), \(cell)", id: "math.grid.nextCell", language: language)
                }
            }
            let body = lines.dropFirst().reduce(lines.first ?? "") { earlier, line in
                L10n.text("\(earlier), next row \(line)", id: "math.grid.nextRow", language: language)
            }
            if name == "cases" { return L10n.text("cases \(body)", id: "math.grid.cases", language: language) }
            if name.hasPrefix("align") {
                return L10n.text("aligned equations \(body)", id: "math.grid.aligned", language: language)
            }
            return L10n.text("matrix \(body)", id: "math.grid.matrix", language: language)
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

        mutating func consumeCommand(_ spelling: String) -> Bool {
            guard chars[index...].starts(with: spelling) else { return false }
            let end = index + spelling.count
            if spelling.last?.isLetter == true, end < chars.count, chars[end].isASCII && chars[end].isLetter {
                return false
            }
            index = end
            return true
        }

        mutating func row(depth: Int, until closing: String? = nil) throws -> ChatLaTeX {
            var nodes: [ChatLaTeX] = []
            var expectsOperand = true
            while true {
                skipSpaces()
                guard let c = next, c != "}", c != "&" else { break }
                if c == "\\", chars[index...].starts(with: "\\\\") || chars[index...].starts(with: "\\end{") { break }
                if let closing, consumeCommand(closing) { return .row(nodes) }

                // A style declaration applies to the remainder of this group,
                // never to the next cell, denominator, or outer expression.
                let display = c == "\\" && consumeCommand(#"\displaystyle"#)
                if display || (c == "\\" && consumeCommand(#"\textstyle"#)) {
                    guard depth < 18, remaining > 0 else { throw Invalid.expression }
                    remaining -= 1
                    let body = try row(depth: depth + 1, until: closing)
                    guard body != .row([]) else { throw Invalid.expression }
                    nodes.append(.styled(display: display, body))
                    return .row(nodes)
                }
                var base = try atom(depth: depth)
                if case .token(let sign, .binary) = base, expectsOperand, ["−", "+", "±"].contains(sign) {
                    base = .token(sign, .text)
                }
                switch base {
                case .space: break
                case .token(let text, let face):
                    expectsOperand = face == .binary || base.isOperator || [",", ";", ":", "−", "+", "±"].contains(text)
                default: expectsOperand = false
                }
                skipSpaces()
                let forceLimits = consumeCommand(#"\limits"#)
                let explicitLimits = forceLimits || consumeCommand(#"\nolimits"#)
                if explicitLimits {
                    guard base.isOperator, remaining > 0 else { throw Invalid.expression }
                    remaining -= 1
                    base = .limits(forceLimits, base)
                    skipSpaces()
                }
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
                if lower != nil || upper != nil {
                    guard base != .space, remaining > 0 else { throw Invalid.expression }
                    remaining -= 1
                    base = .scripts(base, lower: lower, upper: upper)
                } else if explicitLimits {
                    throw Invalid.expression
                }
                nodes.append(base)
            }
            guard closing == nil else { throw Invalid.expression }
            return .row(nodes)
        }

        mutating func atom(depth: Int) throws -> ChatLaTeX {
            skipSpaces()
            guard depth < 18, remaining > 0, let c = next else { throw Invalid.expression }
            remaining -= 1
            index += 1
            if c == "{" {
                let contents = try row(depth: depth + 1)
                guard consume("}"), contents != .row([]) else { throw Invalid.expression }
                return contents
            }
            guard !"^_}&#$%)]⟩".contains(c) else { throw Invalid.expression }
            if c != "\\" {
                if let end = Self.pairs[String(c)] {
                    return try enclosed(String(c), end, closing: end, depth: depth)
                }
                if "=+-−*/<>≤≥≠≈±×÷→".contains(c) { return .token(c == "-" ? "−" : String(c), .binary) }
                return .token(String(c), c.isLetter && c.isASCII ? .variable : .text)
            }

            let start = index
            while let letter = next, letter.isASCII && letter.isLetter { index += 1 }
            if index == start {
                guard let escaped = next else { throw Invalid.expression }
                index += 1
                if ",;:! ".contains(escaped) { return .space }
                if escaped == "|" { return try enclosed("‖", "‖", closing: #"\|"#, depth: depth) }
                if escaped == "{" { return try enclosed("{", "}", closing: #"\}"#, depth: depth) }
                guard "#$%&_".contains(escaped) else { throw Invalid.expression }
                return .token(String(escaped), .text)
            }
            let command = String(chars[start..<index])
            if let accent = Accent(rawValue: command) {
                return try .accent(accent, atom(depth: depth + 1))
            }
            switch command {
            case "frac", "dfrac", "tfrac":
                let fraction = try ChatLaTeX.fraction(atom(depth: depth + 1), atom(depth: depth + 1))
                if command == "frac" { return fraction }
                guard remaining > 0 else { throw Invalid.expression }
                remaining -= 1
                return .styled(display: command == "dfrac", fraction)
            case "sqrt":
                skipSpaces()
                guard next != "[" else { throw Invalid.expression } // indexed radicals are outside the grammar
                return try .radical(atom(depth: depth + 1))
            case "begin": return try grid(depth: depth + 1)
            case "text", "mathrm", "operatorname": return .token(try literal(), .text)
            case "left":
                let left = try delimiter(left: true)
                let body = try row(depth: depth + 1, until: #"\right"#)
                let right = try delimiter(left: false)
                guard body != .row([]), left.isEmpty || right.isEmpty || Self.pairs[left] == right else {
                    throw Invalid.expression
                }
                return .delimited(left, body, right)
            case "lVert", "Vert", "lvert", "vert", "langle", "lbrace":
                guard let left = Self.openings[command], let right = Self.pairs[left] else { throw Invalid.expression }
                let close = command.hasPrefix("l") ? "r" + command.dropFirst() : command
                return try enclosed(left, right, closing: "\\" + close, depth: depth)
            case "quad", "qquad": return .space
            case "sin", "cos", "tan", "arcsin", "arccos", "arctan", "log", "ln", "exp", "max", "min", "lim", "det":
                return .token(command, .text)
            default:
                guard let symbol = Self.symbols[command] else { throw Invalid.expression }
                if ["∑", "∏", "∫", "∮", "∬", "∭"].contains(symbol) { return .token(symbol, .large) }
                return .token(symbol, "≤≥≠≈±×÷·→←⇒⇔∈∉∪∩≡".contains(symbol) ? .binary : .text)
            }
        }

        static let pairs = ["(": ")", "[": "]", "{": "}", "|": "|", "‖": "‖", "⟨": "⟩"]
        static let openings = ["lVert": "‖", "Vert": "‖", "lvert": "|", "vert": "|",
                               "langle": "⟨", "lbrace": "{", "{": "{", "|": "‖"]
        static let closings = ["rVert": "‖", "Vert": "‖", "rvert": "|", "vert": "|",
                               "rangle": "⟩", "rbrace": "}", "}": "}", "|": "‖"]

        mutating func enclosed(_ left: String, _ right: String, closing: String, depth: Int) throws -> ChatLaTeX {
            let body = try row(depth: depth + 1, until: closing)
            guard body != .row([]) else { throw Invalid.expression }
            return .delimited(left, body, right)
        }

        mutating func delimiter(left: Bool) throws -> String {
            skipSpaces()
            if consume(".") { return "" }
            if next == "\\" {
                for (command, symbol) in (left ? Self.openings : Self.closings) {
                    if consumeCommand("\\" + command) { return symbol }
                }
                throw Invalid.expression
            }
            guard let c = next, (left ? "(|[‖⟨" : ")|]‖⟩").contains(c) else { throw Invalid.expression }
            index += 1
            return String(c)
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
