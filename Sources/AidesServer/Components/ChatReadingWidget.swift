import AidesCore
import Foundation

/// A very narrow, display-only widget contract. Recognise the declared,
/// bounded fields and read graph, never a package name or a binding label.
struct ChatReadingWidget: Sendable {
    static func labels(_ definitions: [String: CJ], locale: String?, entry: String)
        -> (component: String?, widget: String?) {
        let tables = ComponentLanguage.order([locale ?? "en"]).compactMap { definitions["locales/" + $0 + ".json"] }
        func value(_ key: String) -> String? {
            for table in tables {
                if let text = table[key]?.stringValue, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return text
                }
            }
            return nil
        }
        return (value("component.name"), value("widget." + entry + ".name"))
    }

    static let fields = ["title", "language", "progress", "updated"]
    let page: ComponentBinding
    let definition: CJ
    let source: CJ
    let operation: CJ
    let list: CJ
    let display: ServiceDisplayUse

    init(_ page: ComponentBinding, binding: ComponentBinding, in state: ServerState) throws {
        let denied = ComponentAdapterError.denied
        guard page.kind == .widget, page.generation != nil,
              try state.activeBinding(page.id).generation == page.generation,
              state.components.widgetLayout?[page.id]?["hidden"] != .bool(true),
              try state.pageConnector(page).id == binding.id,
              let package = state.installed?[binding.component], package.generation != nil,
              let body = package.definition(page), let sources = body["dataSources"]?.arrayValue,
              sources.count == 1, let source = sources.first, source["input"] == .object([:]),
              let key = source["id"]?.stringValue, let op = source["operation"]?.stringValue,
              let node = body["layout"]?.list.first(where: { $0["source"] == .string(key) }),
              node["type"] == .string("list"), node["visibleWhen"] == nil,
              node["fields"] == .array(Self.fields.map(CJ.string)),
              let operations = package.definition(binding)?["operations"]?.arrayValue,
              let read = operations.first(where: { $0["id"] == .string(op) }),
              OperationEligibility.permits(read, "widget"), read["effects"]?.strings == ["read"],
              read["connection"] == nil, read["execution"]?["adapter"] == .string("javascript"),
              read["execution"]?["proposes"] == nil, let dependencies = read["execution"]?["reads"]?.strings,
              dependencies.count == 1, let dependency = dependencies.first,
              let storage = operations.first(where: { $0["id"] == .string(dependency) }),
              let list = storage["execution"], list["adapter"] == .string("storage"),
              list["action"] == .string("list"), list["proposes"] == nil,
              storage["effects"]?.strings == ["read"], storage["connection"] == nil,
              OperationEligibility.permits(storage, "script"),
              let items = read["output"]?["properties"]?["items"], items["type"] == .string("array"),
              let count = items["maxItems"]?.intValue, (1...3).contains(count),
              let shape = items["items"], shape["additionalProperties"] == .bool(false),
              let fields = shape["properties"]?.objectValue, Set(fields.keys) == Set(Self.fields),
              Set(shape["required"]?.strings ?? []) == Set(Self.fields),
              fields["title"]?["type"] == .string("string"), fields["language"]?["type"] == .string("string"),
              fields["updated"]?["format"] == .string("date-time"),
              fields["progress"]?["type"] == .string("integer"),
              fields["progress"]?["minimum"] == .int(0), fields["progress"]?["maximum"] == .int(100)
        else { throw denied }
        self.page = page
        self.definition = body
        self.source = source
        self.operation = read
        self.list = list
        self.display = try ServiceDisplayUse(read, binding: binding, input: .object([:]), in: state)
        let access = try state.storageAccess(binding, execution: list)
        guard access.projection.map({ Set(Self.fields).isSubset(of: $0) }) != false else { throw denied }
    }
}

extension ServerState {
    func analysisWidget(binding: ComponentBinding, scope: ResolvedScope, locale: String? = nil) throws
        -> (page: ComponentBinding, title: String) {
        let denied = ComponentAdapterError.denied
        guard workspaceID == scope.workspaceID, binding.area == scope.areaID, binding.generation != nil,
              binding.projects.isEmpty || binding.projects.contains(where: { $0 == scope.projectID }),
              binding.kind == .connector, let package = installed?[binding.component],
              LocalDatasetUse.applies(binding, in: self), let settings = components.settings[binding.id],
              settings["connection"] == nil else { throw denied }
        let widgets = (bindings ?? []).compactMap { candidate -> ChatReadingWidget? in
            guard candidate.kind == .widget, candidate.component == binding.component,
                  candidate.area == binding.area, candidate.enabled,
                  candidate.projects.isEmpty || candidate.projects.contains(where: { $0 == scope.projectID }),
                  components.settings[candidate.id]?["connector"]?.uuid == binding.id else { return nil }
            return try? ChatReadingWidget(candidate, binding: binding, in: self)
        }
        guard widgets.count == 1, let widget = widgets.first,
              let entry = package.manifest.widgets?.first(where: { $0.id == widget.page.entry }) else { throw denied }
        // Display only. Look up validated component dictionaries in memory,
        // never use the client's locale as a file path or as part of a grant.
        let names = ChatReadingWidget.labels(package.definitions ?? [:], locale: locale, entry: entry.id)
        let component = names.component ?? package.manifest.name
        let title = names.widget ?? entry.name
        let detail = try grantedDataset(binding, execution: widget.list).name
        var parts = [String]()
        for label in [component, title, settings["name"]?.stringValue, detail].compactMap({ $0 }) {
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && !parts.contains(text) { parts.append(String(text.prefix(96))) }
        }
        return (widget.page, parts.joined(separator: " / "))
    }
}
