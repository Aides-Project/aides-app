import AidesCore
import SwiftUI

/// An option is identified by its original JSON value. Labels, translated
/// descriptions and view indices are never sent back as option identities.
struct ComponentConfigurationChoices: View {
    let title: String
    let field: ComponentConfigurationField
    let choices: [ComponentJSON]
    /// A nil format means a typed enum, not a catalog reference.
    let format: String?
    @Binding var value: ComponentJSON?

    private var options: [ComponentJSON] {
        format != nil ? choices.map { .string($0.fieldID) } : choices
    }

    private var missing: String? {
        guard let format, choices.isEmpty else { return nil }
        if format == "dataset", let value, value.arrayValue?.isEmpty != true {
            return ccText("Check the source and reload, or clear the unavailable selection.",
                          "请检查来源并重新载入，或清除失效选择。")
        }
        return ComponentConfiguration.missingReference(format: format, choices: choices) ?? PageField.Issue.noChoices.message
    }

    private var identifier: String { field.identifier }

    @ViewBuilder var body: some View {
        if field.spec.text("type") == "array" {
            multiple
        } else if format != nil {
            let current = value?.stringValue ?? ""
            DesktopPicker(title, selection: Binding(get: { current }, set: { id in
                guard id.isEmpty || choices.contains(where: { $0.fieldID == id }) else { return }
                value = id.isEmpty ? nil : .string(id)
            }), options: ComponentConfiguration.referenceOptions(choices, current: current))
            .accessibilityIdentifier(identifier)
            .disabled(choices.isEmpty && value == nil)
            if let value, !options.contains(value) {
                if !choices.isEmpty {
                    warning(ccText("This selection is unavailable. Choose again or clear it.",
                                   "原选项已失效，请重新选择或清除。"))
                }
                if current.isEmpty { clear }
            }
        } else {
            singleEnum
        }
        if let missing { warning(missing) }
    }

    private var clear: some View {
        Button(L10n.text("Clear")) { value = nil }
            .accessibilityLabel(ccText("Clear \(title)", "清除\(title)"))
            .accessibilityIdentifier(identifier + "-clear")
    }

    @ViewBuilder private var singleEnum: some View {
        let invalid = value.map { !choices.contains($0) } ?? false
        let empty = ccText("Not set", "未设置")
        let items = [DesktopOption(String?.none, empty)] + choices.map {
            DesktopOption(Optional($0.prettyJSON), ComponentConfigurationField.optionName($0))
        }
        DesktopPicker(title, selection: Binding<String?>(
            get: { value?.prettyJSON },
            set: { key in
                guard let key else { value = nil; return }
                if let item = choices.first(where: { $0.prettyJSON == key }) { value = item }
            }), options: items, placeholder: L10n.text("Unavailable"))
        .accessibilityIdentifier(identifier)
        if invalid { warning(PageField.Issue.selection.message) }
    }

    @ViewBuilder private var multiple: some View {
        let items = value?.arrayValue ?? []
        let offered = options
        let invalid = items.filter { !offered.contains($0) }.count
        let malformed = value != nil && value?.arrayValue == nil
        let full = items.count >= (field.spec["maxItems"]?.intValue ?? 10000)
        DisclosureGroup {
            if malformed {
                clear
            } else {
                if invalid > 0 {
                    Button(format == nil ? ccText("Remove unavailable options", "移除失效选项")
                                         : L10n.text("Remove unavailable references")) {
                        value = .array(items.filter(offered.contains))
                    }
                    .accessibilityIdentifier(identifier + "-remove-unavailable")
                }
                ForEach(Array(choices.enumerated()), id: \.element.prettyJSON) { index, row in
                    let option = format == nil ? row : ComponentJSON.string(row.fieldID)
                    let name = format == nil ? ComponentConfigurationField.optionName(row)
                                             : ComponentConfiguration.choiceLabel(row, in: choices)
                    let selected = items.contains(option)
                    ComponentSettingRow(name) {
                        Toggle(name, isOn: Binding(get: { selected }, set: { enabled in
                            value = Self.select(option, enabled: enabled, in: value, offered: offered,
                                                maximum: field.spec["maxItems"]?.intValue)
                        }))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(full && !selected)
                        .accessibilityIdentifier(identifier + "-option-\(index)")
                    }
                }
                if value != nil && !field.required { clear }
            }
        } label: {
            ComponentDisclosureLabel(title,
                                     summary: summary(count: items.count, invalid: invalid, malformed: malformed))
        }
        .componentDisclosure(identifier: identifier)
        .disabled(choices.isEmpty && value == nil)
        if full && offered.contains(where: { !items.contains($0) }) {
            ComponentSettingText(ccText("Deselect an option to choose another.", "取消一项后可改选其他项。"), .detail)
        }
    }

    private func summary(count: Int, invalid: Int, malformed: Bool) -> String {
        if malformed { return ccText("Invalid value", "值无效") }
        if invalid > 0 { return ccText("\(invalid) unavailable", "\(invalid) 项已失效") }
        if value == nil { return ccText("Not set", "未设置") }
        return ccText("\(count) selected", "已选 \(count) 项")
    }

    /// Do not discard an expired item just because a different option changed.
    static func select(_ option: ComponentJSON, enabled: Bool, in value: ComponentJSON?,
                       offered: [ComponentJSON], maximum: Int?) -> ComponentJSON? {
        guard offered.contains(option), value == nil || value?.arrayValue != nil else { return value }
        var items = value?.arrayValue ?? []
        guard enabled != items.contains(option) else { return value }
        if enabled {
            guard items.count < (maximum ?? 10000) else { return value }
            items.append(option)
        } else {
            items.removeAll { $0 == option }
        }
        return .array(items)
    }

    private func warning(_ text: String) -> some View {
        Text(verbatim: text).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            .fixedSize(horizontal: false, vertical: true)
    }
}
