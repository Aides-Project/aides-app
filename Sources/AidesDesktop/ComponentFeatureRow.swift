import AidesCore
import SwiftUI

struct ComponentFeaturesReadyKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension ComponentCapabilitySummary {
    /// Mixed sources may have a common account or service warning. A checked
    /// switch under that heading must not imply that every action is blocked.
    func operationNote(_ row: ComponentJSON, option: ComponentJSON) -> String? {
        let shared = group(for: row)
        if let limit = group(for: row, option: option) {
            return limit.id == shared?.id ? nil : limit.title
        }
        guard row.strings("selected").contains(option.fieldID) else { return nil }
        guard option.flag("selected"), option.flag("available"), row.strings("operations").contains(option.fieldID)
        else { return L10n.text("Unknown") }
        guard shared != nil else { return nil }
        if active.contains(row) { return ccText("Enabled in this Area", "已在此领域启用") }
        if ready.contains(row) { return ccText("Selected for review", "已选，待确认") }
        return L10n.text("Unknown")
    }
}

/// The switches control the user's reviewed selection. A checked switch
/// alone never represents access to a service or permission to run a task.
struct ComponentFeatureRow: View {
    let choices: ComponentFeatureChoices
    let summary: ComponentCapabilitySummary
    let query: String
    let allowsSwitching: Bool
    let update: (String, String, ComponentJSON) -> Void

    private var row: ComponentJSON { choices.row }
    private var group: ComponentCapabilityGroup? { summary.group(for: row) }

    var body: some View {
        if choices.isSource {
            ForEach(choices.filtered(query), id: \.fieldID) { option in
                let limit = summary.group(for: row, option: option)
                let selected = choices.selected.contains(option.fieldID)
                let reason = summary.operationNote(row, option: option)
                let editable = choices.editable && limit?.serviceBlocked != true
                feature(choices.label(option), reason: reason, enabled: editable, selected: selected,
                        identifier: "activation-" + row.activationKey + "-" + option.fieldID,
                        hint: reason == nil ? limit?.title : nil) { on in
                    update("operations", row.text("entry"), choices.selecting(option, enabled: on))
                }
            }
        } else if row.text("reason") != "binding" {
            feature(choices.name, reason: kind, enabled: choices.editable && group?.serviceBlocked != true,
                    selected: !choices.switchedOff, identifier: "activation-" + row.activationKey,
                    hint: group?.title) { on in
                update("enabled", row.activationKey, .bool(on))
            }
        }
    }

    private var kind: String {
        switch row.text("kind") {
        case "skill": ccText("Chat skill", "聊天技能")
        case "view": L10n.text("Page")
        default: L10n.text("Widget")
        }
    }

    private func feature(_ title: String, reason: String?, enabled: Bool, selected: Bool,
                         identifier: String, hint: String?, changed: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).desktopUIFont(.body)
                if let reason {
                    Text(verbatim: reason).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            Toggle(isOn: Binding(get: { selected }, set: { value in
                guard allowsSwitching, enabled, value != selected else { return }
                changed(value)
            })) { Text(verbatim: title) }
                .toggleStyle(.switch).labelsHidden().fixedSize()
                .disabled(!allowsSwitching || !enabled)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityHint(Text(verbatim: [reason, hint].compactMap { $0 }.joined(separator: "\n")))
                .accessibilityIdentifier(identifier)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3)
    }
}

/// A paused Area cannot run activationPreview. Read only the host's saved
/// choices, retaining the distinction between configured and effective state.
struct PausedComponentFeatures: View {
    let item: ComponentJSON
    let client: ComponentClient
    let workspace: Workspace
    var paused = true

    var body: some View {
        let bindings = client.bindings.filter {
            $0["installation"] == item["id"] && $0.text("area") == client.area?.uuidString && $0.items("projects").isEmpty
        }
        if !bindings.isEmpty {
            Section {
                ForEach(bindings, id: \.fieldID) { binding in
                    let enabled = binding["configuredEnabled"]?.boolValue
                    let source = client.bindingSource(binding, workspace: workspace)
                    let name = client.entryTitle(binding)
                    VStack(alignment: .leading, spacing: 6) {
                        if binding.text("kind") == "connector" {
                            Text(verbatim: name).desktopUIFont(.body, weight: .medium)
                            if !source.isEmpty {
                                Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            }
                            let operations = item["connectors"]?[binding.text("entry")]?.items("operations") ?? []
                            let choices = ComponentFeatureChoices(row: binding, item: item)
                            ForEach(operations, id: \.fieldID) { op in
                                saved(choices.label(op),
                                      on: enabled.map { $0 && binding.strings("operations").contains(op.fieldID) })
                            }
                        } else {
                            saved(name, on: enabled)
                        }
                    }
                }
            } header: {
                DesktopSectionHeader(paused ? ccText("Saved permissions while paused", "暂停期间保留的授权") : ccText("Saved permissions", "已保存的授权"))
            }
        }
    }

    @ViewBuilder private func saved(_ name: String, on: Bool?) -> some View {
        if let on {
            Toggle(isOn: .constant(on)) { Text(verbatim: name).fixedSize(horizontal: false, vertical: true) }
                .toggleStyle(.switch).disabled(true)
        } else {
            SettingsDetail(name, value: L10n.text("Unknown"))
        }
    }
}
