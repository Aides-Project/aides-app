import AidesCore
import SwiftUI

/// TextField(value:format:) can keep an old valid binding while the user
/// sees a lone minus sign. A partial number must invalidate this draft,
/// including when the key is optional. Null cannot pass a numeric schema.
struct ComponentNumberEntry: View {
    let title: String
    @Binding var value: ComponentJSON?
    var allowMissing = true
    @ViewState private var entry: String?
    @Environment(\.locale) private var locale

    static func parse(_ input: String, separator: String, allowMissing: Bool) -> ComponentJSON? {
        if input.isEmpty && allowMissing { return nil }
        let raw = input.replacingOccurrences(of: separator, with: ".")
        guard raw.wholeMatch(of: /[+-]?([0-9]+(\.[0-9]+)?|\.[0-9]+)([eE][+-]?[0-9]+)?/) != nil,
              let number = Double(raw), number.isFinite else { return .null }
        return .number(number)
    }

    private var text: String {
        if let entry, parsed(entry) == value { return entry }
        guard case let .number(number) = value else { return "" }
        return number.formatted(.number.locale(locale).grouping(.never).precision(.significantDigits(1...17)))
    }

    private func parsed(_ raw: String) -> ComponentJSON? {
        Self.parse(raw, separator: locale.decimalSeparator ?? ".", allowMissing: allowMissing)
    }

    var body: some View {
        let field = TextField("", text: Binding(get: { text }, set: { input in
            entry = input
            value = parsed(input)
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
