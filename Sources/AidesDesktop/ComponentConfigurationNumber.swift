import AidesCore
import SwiftUI

/// Convert the symbols used by a non-grouping editor, not arbitrary Unicode
/// numbers. Keep decimal strings exact (including trailing zeros) and leave
/// syntax, precision and range checks to the field's existing validator.
struct ComponentNumberFormat {
    private var native: [Character: Character] = [:]
    private var ascii: [Character: Character] = [:]
    private let minus: String
    private let plus: String

    init(locale: Locale) {
        let style = IntegerFormatStyle<Int>(locale: locale).grouping(.never)
        let digits = 1234567890.formatted(style)
        if digits.count == 10 && Set(digits).count == 10 {
            for (raw, glyph) in zip("1234567890", digits) {
                native[raw] = glyph
                ascii[glyph] = raw
            }
        }
        if let separator = locale.decimalSeparator, separator.count == 1, let glyph = separator.first {
            native["."] = glyph
            ascii[glyph] = "."
        }
        // For example Arabic negative numbers may start with ALM followed
        // by '-'. Accept the complete locale prefix only at the start.
        let one = 1.formatted(style)
        let negative = (-1).formatted(style)
        let positive = 1.formatted(style.sign(strategy: .always()))
        minus = negative.hasSuffix(one) ? String(negative.dropLast(one.count)) : "-"
        plus = positive.hasSuffix(one) ? String(positive.dropLast(one.count)) : "+"
    }

    func canonical(_ text: String) -> String {
        var body = text[...]
        var result = ""
        if !minus.isEmpty, body.hasPrefix(minus) {
            result = "-"
            body = body.dropFirst(minus.count)
        } else if !plus.isEmpty, body.hasPrefix(plus) {
            result = "+"
            body = body.dropFirst(plus.count)
        }
        for glyph in body { result.append(ascii[glyph] ?? glyph) }
        return result
    }

    func display(_ text: String) -> String {
        var result = ""
        for char in text {
            if result.isEmpty && char == "-" { result = minus }
            else if result.isEmpty && char == "+" { result = plus }
            else { result.append(native[char] ?? char) }
        }
        return result
    }

    // Only transform complete decimal strings. Keep unfinished drafts
    // verbatim and let the schema check length and scale independently.
    func storedDecimal(_ text: String) -> String {
        let raw = canonical(text)
        return raw.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?/) != nil ? raw : text
    }

    func displayedDecimal(_ raw: String) -> String {
        raw.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?/) != nil ? display(raw) : raw
    }
}

/// Incomplete edits have no numeric representation. Keep their text through
/// a language switch. Re-render complete numbers from the unchanged value.
struct ComponentNumberDraft {
    let text: String
    let locale: Locale
    let value: ComponentJSON?

    func visible(for current: ComponentJSON?, in language: Locale) -> String? {
        guard value == current, value == .null || locale == language else { return nil }
        return text
    }
}

/// TextField(value:format:) can keep an old valid binding while the user
/// sees a lone minus sign. A partial number must invalidate this draft,
/// including when the key is optional. Null cannot pass a numeric schema.
struct ComponentNumberEntry: View {
    let title: String
    @Binding var value: ComponentJSON?
    var allowMissing = true
    @ViewState private var entry: ComponentNumberDraft?
    @Environment(\.locale) private var locale

    static func parse(_ input: String, locale: Locale, allowMissing: Bool) -> ComponentJSON? {
        if input.isEmpty && allowMissing { return nil }
        let raw = ComponentNumberFormat(locale: locale).canonical(input)
        guard raw.wholeMatch(of: /[+-]?([0-9]+(\.[0-9]+)?|\.[0-9]+)([eE][+-]?[0-9]+)?/) != nil,
              let number = Double(raw), number.isFinite else { return .null }
        return .number(number)
    }

    private var text: String {
        if let text = entry?.visible(for: value, in: locale) { return text }
        guard case let .number(number) = value else { return "" }
        return number.formatted(.number.locale(locale).grouping(.never).precision(.significantDigits(1...17)))
    }

    var body: some View {
        let field = TextField("", text: Binding(get: { text }, set: { input in
            let parsed = Self.parse(input, locale: locale, allowMissing: allowMissing)
            entry = ComponentNumberDraft(text: input, locale: locale, value: parsed)
            value = parsed
        })).desktopInput().monospacedDigit().accessibilityLabel(title)
        if allowMissing {
            DesktopEditableValue(title, value: text, onRevert: { [old = value, prior = entry] in
                entry = prior
                value = old
            }) { field }
            .monospacedDigit()
        } else {
            field
        }
    }
}
