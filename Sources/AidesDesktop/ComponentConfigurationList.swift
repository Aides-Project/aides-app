import AidesCore
import SwiftUI

/// Only flat lists with no host-owned choices reach these editors. Never
/// flatten a malformed draft, embedded line break or nested value into text.
struct ComponentConfigurationList: View {
    let title: String
    let identifier: String
    let spec: ComponentJSON
    @Binding var value: ComponentJSON?
    @Environment(\.locale) private var locale

    private var item: ComponentJSON { spec["items"] ?? .null }
    private var itemField: ComponentConfigurationField {
        .init(id: identifier, spec: item, title: title, detail: nil, required: true)
    }
    private var entries: [ComponentJSON] { value?.arrayValue ?? [] }
    private var limit: Int { spec["maxItems"]?.intValue ?? 10_000 }

    enum Editor { case lines, numbers, flags, unavailable }

    var editor: Editor {
        guard spec.text("type") == "array", value == nil || value?.arrayValue != nil,
              item["enum"] == nil, !ComponentConfiguration.hasReference(item) else { return .unavailable }
        switch item.text("type") {
        case "string":
            return entries.allSatisfy { $0.stringValue?.contains(where: \.isNewline) == false } ? .lines : .unavailable
        case "integer", "number":
            return entries.allSatisfy { if case .number = $0 { true } else { $0 == .null } } ? .numbers : .unavailable
        case "boolean":
            return entries.allSatisfy { $0.boolValue != nil } ? .flags : .unavailable
        default: return .unavailable
        }
    }

    private var summary: String {
        if value == nil { return L10n.text("Not set") }
        let count = entries.count
        return L10n.plural("componentConfigurationList.items", count: count)
    }

    var lineSummary: String? {
        guard value != nil, editor == .lines else { return nil }
        if entries == [.string("")] { return L10n.text("1 blank line") }
        if let maximum = spec["maxItems"]?.intValue {
            return L10n.plural("componentConfigurationList.progress", count: maximum,
                               values: [entries.count.formatted(.number.locale(L10n.locale))])
        }
        return entries.count == 1 && entries.first?.stringValue?.trimmed.isEmpty == false ? nil : summary
    }

    private func lineText(_ decimal: ComponentNumberFormat?) -> String {
        guard editor == .lines else { return "" }
        return entries.compactMap(\.stringValue).map { decimal?.displayedDecimal($0) ?? $0 }.joined(separator: "\n")
    }

    func lines(locale: Locale) -> Binding<String> {
        let decimal = item.text("format") == "decimal" ? ComponentNumberFormat(locale: locale) : nil
        return Binding(get: { lineText(decimal) }, set: { raw in
            guard editor == .lines, raw != lineText(decimal) else { return }
            let parts = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            let prior = entries
            value = .array(raw.isEmpty ? [] : parts.enumerated().map { index, part in
                let line = String(part)
                guard let decimal else { return .string(line) }
                // Switching regions must not reinterpret an invalid old row
                // when only its neighbour is edited.
                if prior.indices.contains(index), let old = prior[index].stringValue,
                   decimal.displayedDecimal(old) == line { return prior[index] }
                return .string(decimal.storedDecimal(line))
            })
        })
    }

    func replace(_ index: Int, with entry: ComponentJSON?) {
        guard var list = value?.arrayValue, list.indices.contains(index) else { return }
        switch (editor, entry) {
        case (.numbers, .number(let n)?) where n.isFinite: list[index] = .number(n)
        case (.numbers, .null?): list[index] = .null
        case (.flags, .bool(let flag)?): list[index] = .bool(flag)
        case (.numbers, nil), (.flags, nil): list.remove(at: index)
        default: return
        }
        value = .array(list)
    }

    func appendItem() {
        guard entries.count < limit else { return }
        switch editor {
        case .numbers: value = .array(entries + [.number(0)])
        case .flags: value = .array(entries + [.bool(false)])
        default: break
        }
    }

    @ViewBuilder var body: some View {
        switch editor {
        case .lines:
            DesktopEditableField(title, text: lines(locale: locale), kind: .multiline, displayValue: lineSummary,
                                 editingHint: L10n.text("One item per line"), onRevert: { [old = value] in
                value = old
            })
            .accessibilityIdentifier(identifier)
        case .flags, .numbers:
            let list = entries
            DisclosureGroup {
                if let range = itemField.limits(locale: locale) {
                    ComponentSettingText(L10n.text("Each item \(range)"), .detail)
                        .monospacedDigit()
                }
                ForEach(list.indices, id: \.self) { index in
                    element(index, list[index])
                }
                Button(L10n.text("Add item"), action: appendItem)
                    .disabled(entries.count >= limit)
            } label: {
                ComponentDisclosureLabel(title, summary: summary)
            }
            .componentDisclosure(identifier: identifier)
        case .unavailable:
            ComponentSettingText(title)
            ComponentSettingText(L10n.text("This version can’t edit this list."), .detail)
        }
        if let message = itemIssue {
            Text(verbatim: message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var itemIssue: String? {
        guard editor != .unavailable else { return nil }
        let field = itemField
        for (offset, entry) in entries.enumerated() {
            if let issue = field.invalidValue(entry) {
                return L10n.text("Check item \(offset + 1). \(issue)")
            }
        }
        return nil
    }

    private func element(_ index: Int, _ entry: ComponentJSON) -> some View {
        let name = L10n.text("Item \(index + 1)")
        return ComponentSettingRow(name) {
            HStack(spacing: 8) {
                if case let .bool(flag) = entry {
                    Toggle(name, isOn: Binding(get: { flag }, set: { replace(index, with: .bool($0)) }))
                        .labelsHidden().toggleStyle(.switch)
                } else {
                    ComponentNumberEntry(title: name, value: Binding(get: { entry },
                        set: { replace(index, with: $0) }), allowMissing: false)
                        .frame(maxWidth: 160)
                }
                Button { replace(index, with: nil) } label: {
                    Image(systemName: "minus.circle")
                }
                .accessibilityLabel(L10n.text("Remove item \(index + 1)"))
            }
        }
    }
}
