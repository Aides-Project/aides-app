import Foundation

/// A small TeX display grammar. No expansion, HTML, links, files, evaluation
/// or external renderer. The only layout attributes are script positions.
package struct DisplayFormula: Equatable, Sendable {
    package struct Run: Equatable, Sendable {
        package var text: String
        package let script: Int
    }
    package let runs: [Run]
    package let source: String

    package init(_ value: ComponentJSON) throws {
        guard let text = value.stringValue, text.utf8.count <= 1024 else { throw PlotPresentation.invalid }
        var parser = Parser(remaining: text[...])
        try parser.sequence(depth: 0, script: 0)
        guard parser.remaining.isEmpty, !parser.runs.isEmpty else { throw PlotPresentation.invalid }
        source = text
        runs = parser.runs
    }

    private struct Parser {
        var remaining: Substring
        var runs: [Run] = []
        static let symbols = [
            "pi":"π","theta":"θ","alpha":"α","beta":"β","gamma":"γ","Delta":"Δ","int":"∫",
            "sum":"∑","infty":"∞","pm":"±","times":"×","cdot":"·","le":"≤","ge":"≥","ne":"≠",
            "approx":"≈","sin":"sin","cos":"cos","tan":"tan","ln":"ln","log":"log","exp":"exp",
            "arcsin":"arcsin","arccos":"arccos","arctan":"arctan"
        ]

        mutating func append(_ text: String, _ script: Int) {
            if runs.last?.script == script { runs[runs.count - 1].text += text }
            else { runs.append(Run(text: text, script: script)) }
        }

        mutating func sequence(depth: Int, script: Int) throws {
            guard depth <= 12 else { throw PlotPresentation.invalid }
            var visible = false
            while let ch = remaining.first, ch != "}" {
                visible = visible || ch != " "
                try atom(depth: depth, script: script)
            }
            guard visible else { throw PlotPresentation.invalid }
            if depth > 0, remaining.popFirst() != "}" { throw PlotPresentation.invalid }
        }

        mutating func group(_ depth: Int, _ script: Int) throws {
            guard remaining.popFirst() == "{" else { throw PlotPresentation.invalid }
            try sequence(depth: depth + 1, script: script)
        }

        mutating func atom(depth: Int, script: Int) throws {
            guard let ch = remaining.first else { throw PlotPresentation.invalid }
            if ch == "{" { return try group(depth, script) }
            remaining.removeFirst()
            if ch == "^" || ch == "_" {
                guard let next = remaining.first, !"^_ }".contains(next) else { throw PlotPresentation.invalid }
                return try atom(depth: depth, script: script + (ch == "^" ? 1 : -1))
            }
            if ch == "\\" {
                let name = String(remaining.prefix { $0.isASCII && $0.isLetter })
                remaining.removeFirst(name.count)
                if let symbol = Self.symbols[name] { append(symbol, script); return }
                switch name {
                case "sqrt":
                    append("√(", script)
                    try group(depth, script)
                    append(")", script)
                case "frac":
                    append("(", script)
                    try group(depth, script)
                    append(")⁄(", script)
                    try group(depth, script)
                    append(")", script)
                case "left","right":
                    guard let delimiter = remaining.popFirst(), "()[]|".contains(delimiter) else {
                        throw PlotPresentation.invalid
                    }
                    append(String(delimiter), script)
                default: throw PlotPresentation.invalid
                }
                return
            }
            guard ch.unicodeScalars.count == 1, ch.isLetter || ch.isNumber ||
                    " +-*/=.,()[]|!:;<>′'°·…".contains(ch) ||
                    ch.unicodeScalars.first?.properties.generalCategory == .mathSymbol else {
                throw PlotPresentation.invalid
            }
            append(String(ch), script)
        }
    }
}
