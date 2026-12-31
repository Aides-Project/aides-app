import AidesCore
import SwiftUI

/// Host-supplied form controls. Reference values are opaque identifiers from the
/// catalog, never a place to ask for passwords or unprotected credential strings.
struct ComponentConfiguration: View {
    let schema: ComponentJSON
    @Binding var value: ComponentJSON
    var references: [String: [ComponentJSON]] = [:]
    var copy = ComponentCopy(tables: [:])
    var applyInitialDefaults = true
    @ViewState private var appeared = false

    var body: some View {
        let fields = ComponentConfigurationField.fields(schema, copy: copy)
        if !fields.isEmpty {
            Section {
                ForEach(fields) { field in
                    ComponentConfigurationRow(field: field, references: references, value: Binding(
                        get: { value[field.id] },
                        set: { value = value.updating(field.id, $0) }))
                    .componentSettingsStyle()
                }
            } header: {
                DesktopSectionHeader(L10n.text("Configuration"))
            }
            .onAppear {
                guard !appeared else { return }
                appeared = true
                guard applyInitialDefaults else { return }
                let next = Self.applyingDefaults(schema, to: value)
                if next != value { value = next }
            }
        }
    }

    static let referenceFormats: Set<String> = ["account", "resource", "dataset", "credential", "connection"]

    // Never accept a manifest-specified account, resource or dataset as consent.
    // A reference can only be selected from the current authorized projection.
    static func applyingDefaults(_ schema: ComponentJSON, to value: ComponentJSON) -> ComponentJSON {
        var result = value
        for (key, field) in schema["properties"]?.objectValue ?? [:] where value[key] == nil {
            guard !hasReference(field),
                  let initial = field["default"] else { continue }
            result = result.updating(key, initial)
        }
        return result
    }

    static func hasReference(_ field: ComponentJSON) -> Bool {
        if referenceFormats.contains(field.text("format")) { return true }
        if let item = field["items"], hasReference(item) { return true }
        return field["properties"]?.objectValue?.values.contains { hasReference($0) } == true
    }

    static func eligible(_ rows: [ComponentJSON], for field: ComponentJSON) -> [ComponentJSON] {
        let counts = Dictionary(grouping: rows, by: \.fieldID)
        let allowed = field.strings("enum")
        return rows.filter { !$0.fieldID.isEmpty && counts[$0.fieldID]?.count == 1 && !$0.flag("quarantined")
            && (allowed.isEmpty || allowed.contains($0.fieldID)) }
    }

    static func validReferences(schema: ComponentJSON, value: ComponentJSON, references: [String: [ComponentJSON]]) -> Bool {
        for (key, field) in schema["properties"]?.objectValue ?? [:] {
            let many = field.text("type") == "array"
            let spec = many ? field["items"] ?? .null : field
            let format = spec.text("format")
            guard referenceFormats.contains(format) else { continue }
            guard let current = value[key] else {
                if schema.strings("required").contains(key) { return false }
                continue
            }
            let ids = Set(eligible(references[format] ?? [], for: spec).map(\.fieldID))
            if many && current.arrayValue == nil { return false }
            for choice in many ? value.items(key) : [current] {
                guard let raw = choice.stringValue, ids.contains(raw) else { return false }
            }
        }
        return true
    }

    static func choiceLabel(_ row: ComponentJSON, in choices: [ComponentJSON]) -> String {
        let matches = choices.filter { $0.fieldName == row.fieldName }
        return AreaCollection.distinct(row.fieldName, id: row.fieldID, matches: matches)
    }

    static func referenceOptions(_ choices: [ComponentJSON], current: String) -> [DesktopOption<String>] {
        var options = [DesktopOption("", L10n.text("None"))]
        if !current.isEmpty && !choices.contains(where: { $0.fieldID == current }) {
            options.append(.init(current, L10n.text("Unavailable"), disabled: true))
        }
        options += choices.map { .init($0.fieldID, choiceLabel($0, in: choices)) }
        return options
    }

    static func missingReference(format: String, choices: [ComponentJSON]) -> String? {
        guard choices.isEmpty else { return nil }
        switch format {
        case "resource": return ExternalServiceState.noResources.message
        case "account", "credential", "connection":
            return L10n.text("No eligible connection. Check this component’s access in Settings → Accounts.")
        default: return nil
        }
    }

    /// A draft may be missing a required scalar even when its references are
    /// valid. This is only local feedback; the host checks all values again.
    static func validFields(schema: ComponentJSON, value: ComponentJSON) -> Bool {
        guard let object = value.objectValue, object.count <= 128 else { return false }
        if schema["additionalProperties"] == .bool(false) &&
            !object.keys.allSatisfy({ schema["properties"]?[$0] != nil }) { return false }
        return ComponentConfigurationField.fields(schema, copy: ComponentCopy(tables: [:])).allSatisfy {
            $0.accepts(value[$0.id])
        }
    }
}

private struct ComponentConfigurationRow: View {
    let field: ComponentConfigurationField
    let references: [String: [ComponentJSON]]
    @Binding var value: ComponentJSON?
    @Environment(\.locale) private var locale
    @ViewState private var choseOptionalBoolean = false

    private var title: String {
        field.required ? L10n.text("\(field.title) (required)") : field.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            control
            if let detail = field.detail, !detail.isEmpty {
                ComponentSettingText(detail, .detail)
            }
            if let limits = field.limits(locale: locale), !summarizesMaximum {
                ComponentSettingText(limits, .unit).monospacedDigit()
            }
            if value == nil, let empty = field.explicitEmpty {
                let label = empty == .array([]) ? L10n.text("Use empty list") : L10n.text("Use empty text")
                Button(label) { value = empty }
                    .accessibilityLabel(title + ", " + label)
                    .accessibilityIdentifier(field.identifier + "-empty")
            }
            if !field.required && field.kind == .list && value == .array([]) {
                Button(L10n.text("Leave unset")) { value = nil }
                    .accessibilityLabel(L10n.text("Clear \(title)"))
                    .accessibilityIdentifier(field.identifier + "-clear")
            }
            if let issue {
                Text(verbatim: issue).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(minHeight: 24)
    }

    private var summarizesMaximum: Bool {
        field.kind == .list && field.spec["items"]?.text("type") == "string" &&
        (field.spec["minItems"]?.intValue ?? 0) == 0 && field.spec["maxItems"] != nil &&
        value?.arrayValue != nil && value != .array([.string("")])
    }

    private var issue: String? {
        guard let value else {
            if field.required && field.kind == .toggle { return PageField.Issue.selection.message }
            return nil
        }
        switch field.kind {
        case .date, .instant, .unsupported, .reference, .choice: return nil
        default: return field.invalidValue(value)
        }
    }

    @ViewBuilder private var control: some View {
        switch field.kind {
        case .reference(let format), .references(let format):
            let item = field.spec["items"] ?? field.spec
            let choices = ComponentConfiguration.eligible(references[format] ?? [], for: item)
            ComponentConfigurationChoices(title: title, field: field, choices: choices, format: format, value: $value)
        case .choice, .choices:
            ComponentConfigurationChoices(title: title, field: field, choices: field.options, format: nil, value: $value)
        case .date, .instant:
            ComponentDateSetting(title: title, identifier: field.identifier, instant: field.kind == .instant, value: $value)
        case .toggle:
            boolean
        case .list:
            ComponentConfigurationList(title: title, identifier: field.identifier, spec: field.spec, value: $value)
        case .number:
            ComponentNumberEntry(title: title, value: $value)
                .accessibilityIdentifier(field.identifier)
        case .text:
            DesktopEditableField(title, text: Binding(
                get: { field.displayedText(value, locale: locale) },
                set: { value = field.textValue($0, locale: locale) }
            ), displayValue: value == .string("") ? L10n.text("Empty text") : nil,
               onRevert: { [old = value] in value = old })
            .accessibilityIdentifier(field.identifier)
        case .unsupported:
            ComponentSettingText(title).accessibilityIdentifier(field.identifier)
            ComponentSettingText(L10n.text("This version can’t edit this field."), .detail)
        }
    }

    @ViewBuilder private var boolean: some View {
        if let selected = value?.boolValue, field.spec["default"]?.boolValue != nil, !choseOptionalBoolean {
            ComponentSettingRow(title) {
                Toggle(title, isOn: Binding(get: { selected }, set: { value = .bool($0) }))
                    .labelsHidden().toggleStyle(.switch)
                    .accessibilityIdentifier(field.identifier)
            }
        } else {
            let invalid = value != nil && value?.boolValue == nil
            let empty = invalid ? L10n.text("Invalid value") :
                field.required ? L10n.text("Choose…", id: "componentConfiguration.choose") : L10n.text("Not set")
            DesktopPicker(title, selection: Binding<Bool?>(
                get: { value?.boolValue },
                set: {
                    choseOptionalBoolean = !field.required
                    value = $0.map(ComponentJSON.bool)
                }
            ), options: [DesktopOption(nil, empty, disabled: field.required || invalid),
                         DesktopOption(true, L10n.text("On")), DesktopOption(false, L10n.text("Off", id: "canvasLayoutView.off"))])
                .accessibilityIdentifier(field.identifier)
        }
    }
}
