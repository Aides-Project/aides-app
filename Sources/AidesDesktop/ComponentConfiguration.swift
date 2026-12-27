import AidesCore
import SwiftUI

/// Host-supplied form controls. Reference values are opaque identifiers from the
/// catalog, never a place to ask for passwords or unprotected credential strings.
struct ComponentConfiguration: View {
    let schema: ComponentJSON
    @Binding var value: ComponentJSON
    var references: [String: [ComponentJSON]] = [:]
    var copy = ComponentCopy(tables: [:])

    var body: some View {
        let fields = schema["properties"]?.objectValue ?? [:]
        if !fields.isEmpty {
            Section {
                ForEach(fields.keys.sorted(), id: \.self) { key in
                    if let field = fields[key] {
                        VStack(alignment: .leading, spacing: 5) {
                            control(key, field)
                                .accessibilityIdentifier("component-configuration-" + key)
                            if let help = field["description"]?.stringValue {
                                Text(copy.resolve(help)).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Configuration"))
            }
            .onAppear {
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
            guard !referenceFormats.contains(field.text("format")),
                  !referenceFormats.contains(field["items"]?.text("format") ?? ""),
                  let initial = field["default"] else { continue }
            result = result.updating(key, initial)
        }
        return result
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
        guard matches.count > 1 else { return row.fieldName }
        let id = String(row.fieldID.prefix(8))
        let suffix = matches.filter { $0.fieldID.hasPrefix(id) }.count == 1 ? id : row.fieldID
        return row.fieldName + " (" + suffix + ")"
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

    @ViewBuilder private func control(_ key: String, _ field: ComponentJSON) -> some View {
        let title = copy.resolve(field["title"]?.stringValue ?? key) + (schema.strings("required").contains(key) ? " *" : "")
        let format = field.text("format")
        let text = Binding<String>(
            get: { value[key]?.printable ?? "" },
            set: { value = value.updating(key, $0.isEmpty ? nil : .string($0)) })
        if Self.referenceFormats.contains(format) {
            let choices = Self.eligible(references[format] ?? [], for: field)
            DesktopPicker(title, selection: Binding(get: { text.wrappedValue }, set: { id in
                if id.isEmpty || choices.contains(where: { $0.fieldID == id }) { text.wrappedValue = id }
            }), options: Self.referenceOptions(choices, current: text.wrappedValue))
            if let notice = Self.missingReference(format:format, choices:choices) {
                Text(notice).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal:false,vertical:true)
            }
        } else if !field.items("enum").isEmpty {
            let items = field.items("enum")
            let options = [DesktopOption(String?.none, L10n.text("None"))] + items.map {
                DesktopOption(Optional($0.prettyJSON), $0.printable)
            }
            DesktopPicker(title, selection: Binding<String?>(
                get: { value[key]?.prettyJSON },
                set: { id in value = value.updating(key, items.first { $0.prettyJSON == id }) }
            ), options: options, placeholder: L10n.text("Unavailable"))
        } else if format == "date" || format == "date-time" {
            let style = PageField.formatter()
            DatePicker(title, selection: Binding(get: {
                if let raw = value[key]?.stringValue {
                    if format == "date" { return style.date(from:raw) ?? Date() }
                    return (try? Date(raw, strategy: .iso8601)) ?? Date()
                }
                return Date()
            }, set: {
                value = value.updating(key, .string(format == "date" ? style.string(from:$0) : $0.ISO8601Format()))
            }), displayedComponents: format == "date" ? .date : [.date, .hourAndMinute]).desktopSelectionControl()
        } else {
            switch field.text("type") {
            case "boolean":
                Toggle(title, isOn: Binding(get: { value.flag(key) }, set: { value = value.updating(key, .bool($0)) })).toggleStyle(.switch)
            case "array":
                let options = field["items"]?.items("enum") ?? []
                if let spec = field["items"], Self.referenceFormats.contains(spec.text("format")) {
                    let choices = Self.eligible(references[spec.text("format")] ?? [], for: spec)
                    let ids = Set(choices.map(\.fieldID))
                    DisclosureGroup(title) {
                        ForEach(choices, id: \.fieldID) { row in
                            Toggle(Self.choiceLabel(row, in: choices), isOn: Binding(get: {
                                value.strings(key).contains(row.fieldID)
                            }, set: { enabled in
                                var list = value.strings(key).filter { $0 != row.fieldID }
                                if enabled { list.append(row.fieldID) }
                                value = value.updating(key, .array(list.map(ComponentJSON.string)))
                            })).toggleStyle(.switch)
                        }
                        if !Set(value.strings(key)).isSubset(of: ids) {
                            Button(L10n.text("Remove unavailable references")) {
                                value = value.updating(key, .array(value.strings(key).filter(ids.contains).map(ComponentJSON.string)))
                            }.buttonStyle(.desktopFlat)
                        }
                        if choices.isEmpty { Text(Self.missingReference(format: spec.text("format"), choices: choices) ?? L10n.text("Unavailable")) }
                    }
                } else if options.isEmpty {
                    let lines = Binding<String>(get: { value.strings(key).joined(separator: "\n") },
                        set: { value = value.updating(key, .array($0.components(separatedBy: "\n").map(ComponentJSON.string))) })
                    DesktopEditableField(title, text: lines, kind: .multiline, onRevert: { [old = value[key]] in
                        value = value.updating(key, old)
                    })
                } else {
                    DisclosureGroup(title) {
                        ForEach(options, id: \.printable) { option in
                            Toggle(option.printable, isOn: Binding(get: { value.items(key).contains(option) }, set: { included in
                                var list = value.items(key).filter { $0 != option }
                                if included { list.append(option) }
                                value = value.updating(key, .array(list))
                            })).toggleStyle(.switch)
                        }
                    }
                }
            case "integer", "number":
                let number = Binding<Double?>(get: {
                    if case let .number(n) = value[key] { return n }
                    return nil
                }, set: { value = value.updating(key, $0.map(ComponentJSON.number)) })
                DesktopEditableValue(title, value: number.wrappedValue?.formatted() ?? "", onRevert: { [old = value[key]] in
                    value = value.updating(key, old)
                }) {
                    TextField("", value: number, format: .number).desktopInput()
                }
            case "string":
                DesktopEditableField(title, text: text, onRevert: { [old = value[key]] in
                    value = value.updating(key, old)
                })
            default:
                Text(verbatim: title)
                Text(L10n.text("Unavailable")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
    }
}
