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

extension ComponentFeatureChoices {
    /// A shipped name may already end in a service-approval marker. Hide
    /// only that exact suffix when the host independently supplies the same
    /// inline status. Search, binding names and operation labels stay intact.
    func inlineName(servicePending: Bool) -> String {
        let title = name
        guard servicePending else { return title }
        for suffix in [" (pending approval)", "（待审批）"] where title.hasSuffix(suffix) {
            let base = String(title.dropLast(suffix.count))
            if !base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return base }
        }
        return title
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
    var disclosure: ComponentFeatureExpansion?
    var sharedReason = false

    private var row: ComponentJSON { choices.row }
    private var group: ComponentCapabilityGroup? { summary.group(for: row) }

    var body: some View {
        if choices.isSource {
            ComponentFeatureOperations(choices: choices, query: query) { option in
                let limit = summary.group(for: row, option: option)
                let reason = summary.operationNote(row, option: option)
                ComponentFeatureLine(
                    title: choices.label(option), selected: choices.selected.contains(option.fieldID),
                    identifier: "activation-" + row.activationKey + "-" + option.fieldID,
                    reason: reason, hint: reason == nil ? limit?.title : nil,
                    editable: allowsSwitching && choices.editable && limit?.serviceBlocked != true
                ) { on in
                    update("operations", row.text("entry"), choices.selecting(option, enabled: on))
                }
            }
        } else if row.text("reason") != "binding" {
            ComponentFeatureLine(
                title: choices.inlineName(servicePending: group?.id == "approval"), selected: !choices.switchedOff,
                identifier: "activation-" + row.activationKey, reason: sharedReason ? nil : group?.title,
                hint: sharedReason ? group?.title : nil, disclosure: disclosure,
                editable: allowsSwitching && choices.editable && group?.serviceBlocked != true
            ) { on in
                update("enabled", row.activationKey, .bool(on))
            }
        }
    }
}

/// Keep operation identity when a filter changes its position. The first
/// visible option follows its source label without an extra separator.
private struct ComponentFeatureOperations<Content: View>: View {
    let choices: ComponentFeatureChoices
    let query: String
    @ViewBuilder let content: (ComponentJSON) -> Content

    var body: some View {
        let options = choices.visibleOptions(query)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(options, id: \.fieldID) { option in
                if option.fieldID != options.first?.fieldID { ComponentSettingSeparator() }
                content(option)
            }
        }
    }
}

private struct ComponentFeatureLine: View {
    let title: String
    let selected: Bool?
    let identifier: String
    var reason: String?
    var hint: String?
    var disclosure: ComponentFeatureExpansion?
    var editable = false
    var changed: ((Bool) -> Void)?

    var body: some View {
        if let selected {
            VStack(alignment: .leading, spacing: 4) {
                toggle(selected)
                if let reason {
                    ComponentSettingText(reason, .detail).accessibilityHidden(true)
                }
            }
        } else {
            SettingsDetail(title, value: ccText("Not verified", "无法核实"))
                .accessibilityIdentifier(identifier)
        }
    }

    @ViewBuilder private func toggle(_ selected: Bool) -> some View {
        let control = Toggle(isOn: Binding(get: { selected }, set: { value in
            guard editable, value != selected else { return }
            changed?(value)
        })) { Text(verbatim: title) }
            .toggleStyle(.switch).labelsHidden().fixedSize()
            .disabled(!editable || changed == nil)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityHint(Text(verbatim: [reason, hint].compactMap { $0 }.joined(separator: "\n")))
            .accessibilityIdentifier(identifier)
        if let disclosure {
            // Wrap only the disclosure. Keep a single native control for each
            // action, including while changing the font size or window width.
            HStack(alignment: .top, spacing: 16) {
                SettingsPairLayout(stackedSpacing: 8) {
                    ComponentSettingText(title).accessibilityHidden(true).frame(minHeight: 28)
                    disclosure.button
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                control.frame(minHeight: 28)
            }
        } else {
            ComponentSettingRow {
                ComponentSettingText(title).accessibilityHidden(true)
            } control: { control }
        }
    }
}

struct ComponentFeatureExpansion: View {
    let settings: ComponentEntrySettings
    @Binding var draft: ComponentEntryDraft
    let title: String
    let name: String
    let key: String

    var button: some View {
        ComponentDisclosureButton(title: title, isExpanded: $draft.expanded)
            .accessibilityLabel(Text(verbatim: title + ", " + name))
            .accessibilityIdentifier("activation-advanced-" + key)
    }

    @ViewBuilder var details: some View {
        if draft.expanded { settings.padding(.leading, 20) }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $draft.expanded) {
            settings
        } label: {
            let unsaved = ccText("Unsaved changes", "待保存")
            HStack(spacing: 8) {
                Text(verbatim: title)
                if draft.dirty { ComponentSettingText(unsaved, .detail) }
            }
            .accessibilityLabel(Text(verbatim: title + ", " + name + (draft.dirty ? ", " + unsaved : "")))
        }
        .componentSecondaryDisclosure(identifier: "activation-advanced-" + key)
    }
}

/// A saved choice describes intent only. A legacy host may omit the saved
/// state or restrict access even when the user has selected the operation.
struct ComponentSavedFeature {
    let binding: ComponentJSON?

    static func bindings(in bindings: [ComponentJSON], item: ComponentJSON, area: UUID?,
                         row: ComponentJSON) -> [ComponentJSON] {
        guard let area, !item.fieldID.isEmpty else { return [] }
        return bindings.filter {
            $0["installation"] == item["id"] && $0.text("area") == area.uuidString &&
            $0.activationKey == row.activationKey && ($0["projects"] == nil || $0["projects"] == .array([]))
        }
    }

    func selected(operation: String? = nil) -> Bool? {
        guard let binding, let enabled = binding["configuredEnabled"]?.boolValue else { return nil }
        guard enabled, let operation else { return enabled }
        guard let ids = binding["operations"]?.arrayValue, ids.allSatisfy({ $0.stringValue != nil }) else { return nil }
        return ids.contains(.string(operation))
    }

    var note: String? {
        guard selected() == true else { return nil }
        return binding?["enabled"] == .bool(false)
            ? ccText("Selected, currently unavailable", "已选，暂不可用")
            : ccText("Saved selection", "已保存的选择")
    }

    func operationNote(_ id: String) -> String? {
        guard selected(operation: id) == true, let binding, binding["enabled"] != .bool(false),
              let available = binding["availableOperations"]?.arrayValue, !available.contains(.string(id))
        else { return nil }
        return ccText("Selected, currently unavailable", "已选，暂不可用")
    }
}

/// The grouped compatibility path renders every declared entry, even if the
/// host did not return a binding. Never substitute a disabled switch for an
/// unknown choice or merge accounts into a single apparent permission.
struct ReadOnlyComponentFeatureRow: View {
    let item: ComponentJSON
    let client: ComponentClient
    let workspace: Workspace
    let row: ComponentJSON
    let query: String

    var body: some View {
        let choices = ComponentFeatureChoices(row: row, item: item)
        let bindings = ComponentSavedFeature.bindings(in: client.bindings, item: item, area: client.area, row: row)
        VStack(alignment: .leading, spacing: 0) {
            if choices.isSource && !choices.options.isEmpty {
                ComponentSettingText(choices.name, .source)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 8)
            }
            if bindings.isEmpty {
                saved(choices, selection: .init(binding: nil))
            } else {
                ForEach(bindings, id: \.fieldID) { binding in
                    if binding.fieldID != bindings.first?.fieldID { ComponentSettingSeparator() }
                    let source = client.bindingSource(binding, workspace: workspace)
                    if !source.isEmpty {
                        ComponentSettingText(source, .source).padding(.bottom, 4)
                    }
                    saved(choices, selection: .init(binding: binding),
                          suffix: bindings.count > 1 ? "-" + binding.fieldID : "")
                }
            }
        }
    }

    @ViewBuilder private func saved(_ choices: ComponentFeatureChoices, selection: ComponentSavedFeature,
                                    suffix: String = "") -> some View {
        let key = "activation-" + row.activationKey
        if choices.isSource && !choices.options.isEmpty {
            if let note = selection.note {
                ComponentSettingText(note, .detail).padding(.bottom, 8)
            }
            ComponentFeatureOperations(choices: choices, query: query) { option in
                let selected = selection.selected(operation: option.fieldID)
                let reason = selection.operationNote(option.fieldID)
                ComponentFeatureLine(
                    title: choices.label(option), selected: selected,
                    identifier: key + "-" + option.fieldID + suffix, reason: reason,
                    hint: selected == true && reason == nil ? selection.note : nil
                )
            }
        } else {
            ComponentFeatureLine(title: choices.name, selected: selection.selected(), identifier: key + suffix,
                                 reason: selection.note)
        }
    }
}
