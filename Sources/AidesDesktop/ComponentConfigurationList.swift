import AidesCore
import SwiftUI

/// Only flat lists with no host-owned choices reach these editors. Never
/// flatten a malformed draft, embedded line break or nested value into text.
struct ComponentConfigurationList: View {
    let title: String
    let identifier: String
    let spec: ComponentJSON
    @Binding var value: ComponentJSON?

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
        if value == nil { return ccText("Not set", "未设置") }
        let count = entries.count
        return ccText(count == 1 ? "1 item" : "\(count) items", "\(count) 项")
    }

    private var lineText: String {
        editor == .lines ? entries.compactMap(\.stringValue).joined(separator: "\n") : ""
    }

    var lineSummary: String? {
        guard value != nil, editor == .lines else { return nil }
        if entries == [.string("")] { return ccText("1 blank line", "1 个空行") }
        if let maximum = spec["maxItems"]?.intValue {
            return ccText("\(entries.count) of \(maximum) items", "已填 \(entries.count) 项，最多 \(maximum) 项")
        }
        return entries.count == 1 && !lineText.trimmed.isEmpty ? nil : summary
    }

    var lines: Binding<String> {
        Binding(get: { lineText }, set: { raw in
            guard editor == .lines, raw != lineText else { return }
            let parts = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            value = .array(raw.isEmpty ? [] : parts.map { .string(String($0)) })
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
            DesktopEditableField(title, text: lines, kind: .multiline, displayValue: lineSummary,
                                 editingHint: ccText("One item per line", "每行一项"), onRevert: { [old = value] in
                value = old
            })
            .accessibilityIdentifier(identifier)
        case .flags, .numbers:
            let list = entries
            DisclosureGroup {
                if let range = itemField.limits {
                    ComponentSettingText(ccText("Each item \(range)", "每项 \(range)"), .detail)
                        .monospacedDigit()
                }
                ForEach(list.indices, id: \.self) { index in
                    element(index, list[index])
                }
                Button(ccText("Add item", "添加一项"), action: appendItem)
                    .disabled(entries.count >= limit)
            } label: {
                ComponentDisclosureLabel(title, summary: summary)
            }
            .componentDisclosure(identifier: identifier)
        case .unavailable:
            ComponentSettingText(title)
            ComponentSettingText(ccText("This version can’t edit this list.", "此版本无法编辑此列表。"), .detail)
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
                return ccText("Check item \(offset + 1). \(issue)", "请检查第 \(offset + 1) 项。\(issue)")
            }
        }
        return nil
    }

    private func element(_ index: Int, _ entry: ComponentJSON) -> some View {
        let name = ccText("Item \(index + 1)", "第 \(index + 1) 项")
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
                .accessibilityLabel(ccText("Remove item \(index + 1)", "移除第 \(index + 1) 项"))
            }
        }
    }
}
