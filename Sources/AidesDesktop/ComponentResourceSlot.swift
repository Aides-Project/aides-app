import AidesCore
import SwiftUI

struct ComponentResourceSlot: View {
    let spec: ComponentJSON
    let datasets: [ComponentJSON]
    @Binding var binding: ComponentJSON
    var copy = ComponentCopy(tables: [:])

    private var documents: Bool { spec.text("type") == "documents" }
    private var key: String { spec.fieldID }
    private var slots: ComponentJSON { binding["slots"] ?? .object([:]) }
    private var grant: ComponentJSON { slots[key] ?? .object([:]) }
    private var choices: [ComponentJSON] { datasets.filter { !$0.flag("quarantined") && $0.flag("documents") == documents } }
    private var selected: ComponentJSON? {
        choices.first(where: { $0.fieldID == grant.text("dataset") })
    }
    private var manager: Bool { grant.strings("permissions").contains("manage") }
    private func set(_ value:ComponentJSON?) {
        binding = binding.updating("dataset",nil).updating("slots",slots.updating(key,value))
    }
    private func defaults(_ set:ComponentJSON, manage:Bool) -> ComponentJSON {
        var result: [String:ComponentJSON] = ["dataset":.string(set.fieldID)]
        var permissions = documents ? ["list"] : ["read"]
        if manage { permissions.append("manage") }
        else if !documents {
            var fields = [String:ComponentJSON]()
            for collection in spec.items("collections") {
                let names = collection["schema"]?.strings("required") ?? []
                fields[collection.fieldID] = .array((names.isEmpty ? ["id"] : names).map(ComponentJSON.string))
            }
            result["fields"] = .object(fields)
        }
        result["permissions"] = .array(permissions.map(ComponentJSON.string))
        return .object(result)
    }
    private func permission(_ name:String) -> Binding<Bool> {
        Binding(get:{ grant.strings("permissions").contains(name) },set:{ enabled in
            var names = Set(grant.strings("permissions"))
            if enabled { names.insert(name) } else { names.remove(name) }
            set(names.isEmpty ? nil : grant.updating("permissions",.array(names.sorted().map(ComponentJSON.string))))
        })
    }
    private func projected(_ field:String, in collection:String) -> Binding<Bool> {
        Binding(get:{ grant["fields"]?.strings(collection).contains(field) == true }, set:{ enabled in
            let fields = grant["fields"] ?? .object([:])
            var names = Set(fields.strings(collection))
            if enabled { names.insert(field) } else { names.remove(field) }
            set(grant.updating("fields",fields.updating(collection,.array(names.sorted().map(ComponentJSON.string)))))
        })
    }
    var body: some View {
        let options = choices
        DesktopPicker(copy.resolve(spec.fieldName), selection: Binding(get:{ grant.text("dataset") },set:{ id in
            guard let choice = choices.first(where:{ $0.fieldID == id }) else { set(nil); return }
            set(defaults(choice,manage:!documents && choice["manager"] == binding["installation"] && choice["definition"] == spec))
        }), options: [DesktopOption("", L10n.text("None"))] + options.map { item in
            DesktopOption(item.fieldID, ComponentConfiguration.choiceLabel(item, in: options))
        }, placeholder: L10n.text("Unavailable"))
        if let selected {
            if documents {
                ForEach(Self.documentAccess, id: \.key) { access in
                    if access.key != "manage" || selected["manager"] == binding["installation"] {
                        Toggle(access.value, isOn: permission(access.key)).toggleStyle(.switch)
                    }
                }
            } else {
                if selected["manager"] == binding["installation"] && selected["definition"] == spec {
                    Toggle(L10n.text("Allow managed writes"),isOn:Binding(get:{ manager },
                        set:{ set(defaults(selected,manage:$0)) })).toggleStyle(.switch)
                }
                if !manager {
                    Text(L10n.text("Read-only fields")).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    ForEach(spec.items("collections"),id:\.fieldID) { collection in
                        projection(collection,selected)
                    }
                }
            }
        }
    }

    static var documentAccess: KeyValuePairs<String, String> {
        [
            "list": ccText("List copies", "允许列出副本"),
            "search": ccText("Search passages", "允许搜索段落"),
            "read": ccText("Read content", "允许读取内容"),
            "reference": ccText("Cite content", "允许引用"),
            "outbound": ccText("Request permission to send content", "允许申请外发"),
            "manage": ccText("Manage copies", "允许管理副本")
        ]
    }

    @ViewBuilder private func projection(_ collection:ComponentJSON,_ set:ComponentJSON) -> some View {
        let schema = collection["schema"]
        let source = set["definition"]?.items("collections").first(where:{ $0.fieldID == collection.fieldID })?["schema"]
        let properties = schema?["properties"]?.objectValue ?? [:]
        ForEach(properties.keys.sorted(),id:\.self) { name in
            let required = schema?.strings("required").contains(name) == true
            let available = source?["properties"]?[name]?["type"] == properties[name]?["type"] && source != nil
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: projected(name, in: collection.fieldID)) {
                    Text(verbatim: name)
                    Text(verbatim: collection.fieldID).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }.toggleStyle(.switch).disabled(required || !available)
                if !available && required { Text(L10n.text("Missing required field")).foregroundStyle(DesktopWarning()) }
            }
        }
    }
}
