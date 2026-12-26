import Foundation
import SwiftUI

/// A bounded, purely lexical reader for chat snippets. No grammar or expression
/// is loaded from the sender, and the original string is never rewritten.
enum ChatCodeSyntax: String, Sendable, CaseIterable {
    case swift = "Swift", python = "Python", js = "JavaScript", ts = "TypeScript"
    case shell = "Shell", sql = "SQL", json = "JSON", html = "HTML", css = "CSS"
    case yaml = "YAML", diff, mermaid = "Mermaid", plain

    init(_ info: String?) {
        switch info?.prefix(48).split(whereSeparator: \.isWhitespace).first?.lowercased() {
        case "swift": self = .swift
        case "python", "python3", "py": self = .python
        case "js", "jsx", "mjs", "javascript": self = .js
        case "ts", "tsx", "typescript": self = .ts
        case "sh", "shell", "bash", "zsh", "fish": self = .shell
        case "sql", "postgresql", "mysql", "sqlite": self = .sql
        case "json", "jsonl": self = .json
        case "html", "htm": self = .html
        case "css": self = .css
        case "yaml", "yml": self = .yaml
        case "diff", "patch": self = .diff
        case "mermaid": self = .mermaid
        default: self = .plain
        }
    }

    private enum Token: Sendable {
        case keyword, literal, comment, number, identifier, deletion, addition

        func color(dark: Bool, contrast: Bool) -> Color {
            let rgb: Int = switch self {
            case .keyword: dark ? 0xEABBFF : 0x7C237F
            case .literal, .deletion: dark ? 0xFFB3A8 : 0xA12623
            case .comment, .addition: dark ? 0xA4DFA4 : 0x23652F
            case .number: dark ? 0xA0C6FF : 0x1D45A2
            case .identifier: dark ? 0x85E4E8 : 0x066268
            }
            func channel(_ value: Int) -> Double {
                let c = Double(value & 255) / 255
                return contrast ? 0.65 * c + (dark ? 0.35 : 0) : c
            }
            return Color(red: channel(rgb >> 16), green: channel(rgb >> 8), blue: channel(rgb))
        }
    }

    private struct Lexer: Sendable {
        let expression: NSRegularExpression
        let tokens: [Token]
        init?(_ rules: [(String, Token)]) {
            guard !rules.isEmpty, let expression = try? NSRegularExpression(
                pattern: rules.map { "(" + $0.0 + ")" }.joined(separator: "|"),
                options: .anchorsMatchLines
            ) else { return nil }
            self.expression = expression
            tokens = rules.map(\.1)
        }
    }

    private static let lexers = Dictionary(uniqueKeysWithValues: allCases.compactMap { language in
        Lexer(language.rules).map { (language, $0) }
    })

    private var rules: [(String, Token)] {
        let comment = (#"/\*[\s\S]*?(?:\*/|\z)"#, Token.comment)
        let string = (#""(?:\\.|[^"\\\r\n])*+"?"#, Token.literal)
        let single = (#"'(?:\\.|[^'\\\r\n])*+'?"#, Token.literal)
        let key = (#""(?:\\.|[^"\\\r\n])*+"(?=[ \t]*:)"#, Token.identifier)
        let numeric = (#"\b(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)"#, Token.number)
        let property = (#"(?<![\w-])[\w-]++(?=[ \t]*:)"#, Token.identifier)
        func words(_ list: String) -> (String, Token) {
            (#"\b(?:"# + list.replacing(" ", with: "|") + #")\b"#, .keyword)
        }
        switch self {
        case .swift, .js, .ts:
            let keywords = self == .swift ?
                "actor any as associatedtype async await break case catch class continue default defer do else enum extension false fileprivate final for func guard if import in init internal is let mutating nil nonisolated open override private protocol public return self some static struct super switch throw throws true try typealias var weak where while" :
                "abstract as async await break case catch class const continue default delete do else enum export extends false finally for from function if implements import in instanceof interface let new null of private protected public readonly return static super switch this throw true try type typeof undefined var void while yield"
            return [(#"//[^\r\n]*"#, .comment), comment, string, single,
                    (#"`(?:\\.|[^`\\])*+`?"#, .literal), words(keywords), numeric,
                    (#"\b[A-Z]\w*"#, .identifier), (#"\b\w++(?=\()"#, .identifier)]
        case .python:
            return [(#"#[^\r\n]*"#, .comment), (#"'''[\s\S]*?(?:'''|\z)"#, .literal),
                    (#""""[\s\S]*?(?:"""|\z)"#, .literal), string, single,
                    words("False True None and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield"),
                    numeric, (#"\b\w++(?=\()"#, .identifier)]
        case .shell:
            return [(#"#[^\r\n]*"#, .comment), string, single, (#"\$\{?[\w@#?]+\}?"#, .identifier),
                    words("case do done echo elif else esac exit export fi for function if in local printf read return set then until while"), numeric]
        case .sql:
            return [(#"--[^\r\n]*"#, .comment), comment, single, string,
                    (#"(?i)\b(?:select|distinct|insert|into|values|update|set|delete|from|alter|create|drop|table|where|inner|left|right|outer|join|on|as|and|or|not|is|null|order|group|by|limit|asc|desc|count|sum|avg|case|when|then|else|end|having|union|with)\b"#, .keyword), numeric]
        case .json:
            return [key, string, numeric, words("true false null")]
        case .html:
            return [(#"<!--[\s\S]*?(?:-->|\z)"#, .comment), (#"</?[a-zA-Z][\w:-]*"#, .keyword),
                    (#"(?<![\w:-])[\w:-]++(?=[ \t]*=)"#, .identifier), string, single]
        case .css:
            return [comment, string, single, property, (#"#[\da-fA-F]{3,8}\b"#, .number),
                    (#"[.#][a-zA-Z_-][\w-]*"#, .keyword), numeric]
        case .yaml:
            return [(#"#[^\r\n]*"#, .comment), key, string, single, property,
                    words("true false null yes no"), numeric]
        case .diff:
            return [(#"^(?:@@|diff |index |--- |\+\+\+ )[^\r\n]*"#, .keyword),
                    (#"^\+[^\r\n]*"#, .addition), (#"^-[^\r\n]*"#, .deletion)]
        case .mermaid, .plain: return []
        }
    }

    func highlighted(_ source: String, dark: Bool, contrast: Bool) -> AttributedString {
        guard let lexer = Self.lexers[self], source.utf8.count <= 128 * 1024 else { return AttributedString(source) }
        var output = AttributedString()
        var start = source.startIndex
        var count = 0
        lexer.expression.enumerateMatches(in: source, range: NSRange(source.startIndex..., in: source)) { match, _, stop in
            guard !Task.isCancelled, count < 4_096 else { stop.pointee = true; return }
            guard let match, let range = Range(match.range, in: source),
                  let group = lexer.tokens.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound })
            else { return }
            if start < range.lowerBound { output.append(AttributedString(source[start..<range.lowerBound])) }
            var piece = AttributedString(source[range])
            piece.swiftUI.foregroundColor = lexer.tokens[group].color(dark: dark, contrast: contrast)
            output.append(piece)
            start = range.upperBound
            count += 1
        }
        output.append(AttributedString(source[start...]))
        return output
    }
}
