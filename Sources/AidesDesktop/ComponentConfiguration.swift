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
        Section {
            ForEach(fields.keys.sorted(), id: \.self) { key in
                if let field = fields[key] {
                    control(key, field)
                    if let help = field["description"]?.stringValue {
                        Text(copy.resolve(help)).desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Configuration"))
        }
        .onAppear {
            for (key, field) in fields where value[key] == nil {
                if let initial = field["default"] { value = value.updating(key, initial) }
            }
        }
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
        if ["account","resource","dataset","credential","connection"].contains(format) {
            let choices = references[format] ?? []
            Picker(title, selection: text) {
                Text(L10n.text("None")).tag("")
                if !text.wrappedValue.isEmpty && !choices.contains(where: { $0.fieldID == text.wrappedValue }) {
                    Text(L10n.text("Unavailable")).tag(text.wrappedValue).disabled(true)
                }
                ForEach(choices, id: \.fieldID) { Text($0.fieldName).tag($0.fieldID) }
            }.desktopSelectionControl()
            if let notice = Self.missingReference(format:format, choices:choices) {
                Text(notice).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal:false,vertical:true)
            }
        } else if !field.items("enum").isEmpty {
            Picker(title, selection: Binding(get: { value[key]?.printable ?? "" },
                set: { option in value = value.updating(key, field.items("enum").first { $0.printable == option }) })) {
                Text(L10n.text("None")).tag("")
                ForEach(field.items("enum"), id: \.printable) { Text($0.printable).tag($0.printable) }
            }.desktopSelectionControl()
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
                if options.isEmpty {
                    TextField("", text: Binding(get: { value.strings(key).joined(separator: "\n") },
                        set: { value = value.updating(key, .array($0.components(separatedBy: "\n").map(ComponentJSON.string))) }),
                        axis: .vertical).desktopInput(.multiline, label: title)
                } else {
                    DisclosureGroup(title) {
                        ForEach(options, id: \.printable) { option in
                            Toggle(option.printable, isOn: Binding(get: { value.items(key).contains(option) }, set: { included in
                                var list = value.items(key).filter { $0 != option }
                                if included { list.append(option) }
                                value = value.updating(key, .array(list))
                            }))
                        }
                    }
                }
            case "integer", "number":
                TextField("", value: Binding<Double?>(get: {
                    if case let .number(n) = value[key] { return n }
                    return nil
                }, set: { value = value.updating(key, $0.map(ComponentJSON.number)) }), format: .number).desktopInput(label: title)
            case "string": TextField("", text: text).desktopInput(label: title)
            default: Text(title + " · " + L10n.text("Unavailable")).foregroundStyle(.secondary)
            }
        }
    }
}
