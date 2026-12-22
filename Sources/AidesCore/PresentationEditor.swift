import Foundation

/// An opt-in v4 editor may copy plain values into an isolated set of form
/// fields. Its outputs cannot become parameters of an automatic read.
package struct PresentationEditor {
    package struct Selection {
        package let id, source, key, field, target: String
    }
    package struct Append {
        package let action, field, target, label, labels: String
    }
    package struct Version {
        package let action, open: String
        package let fields: [String]
    }
    package let form, show: String
    package let fields, reset, fill: [String]
    package let selection: Selection?
    package let append: Append?
    package let version: Version?
    package var keys: [String] { fields + reset + (version?.fields ?? []) }

    package init?(_ page: ComponentJSON) throws {
        guard let spec = page["navigation"]?["editor"] else { return nil }
        let invalid = StorageError("layout: invalid navigation.editor")
        func check(_ value: ComponentJSON, _ allowed: Set<String>) throws {
            guard let object = value.objectValue, Set(object.keys).isSubset(of:allowed) else { throw invalid }
        }
        func name(_ value: ComponentJSON?) throws -> String {
            guard let text = value?.stringValue, text.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_-]{0,127}/) != nil
            else { throw invalid }
            return text
        }
        func names(_ value: ComponentJSON?) throws -> [String] {
            guard let list = value?.arrayValue, list.count <= 24 else { throw invalid }
            let items = try list.map { try name($0) }
            guard Set(items).count == items.count else { throw invalid }
            return items
        }
        try check(spec,["form","fields","fill","reset","show","version","append","select"])
        form = try name(spec["form"])
        show = try name(spec["show"])
        fields = try names(spec["fields"])
        reset = try names(spec["reset"] ?? .array([]))
        fill = try names(spec["fill"])
        if let v = spec["version"] {
            try check(v,["action","open","fields"])
            version = try Version(action:name(v["action"]), open:name(v["open"]), fields:names(v["fields"]))
        } else { version = nil }
        if let v = spec["append"] {
            try check(v,["action","field","target","label","labels"])
            append = try Append(action:name(v["action"]), field:name(v["field"]), target:name(v["target"]),
                                label:name(v["label"]), labels:name(v["labels"]))
        } else { append = nil }
        if let v = spec["select"] {
            try check(v,["id","source","key","field","target"])
            selection = try Selection(id:name(v["id"]), source:name(v["source"]), key:name(v["key"]),
                                      field:name(v["field"]), target:name(v["target"]))
        } else { selection = nil }

        let reserved = Set(keys + [show])
        let actions = fill + [version?.action,append?.action].compactMap { $0 }
        let declared = Set((page["actions"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue })
        guard page["presentationVersion"]?.intValue == 4, !fields.isEmpty, !fill.isEmpty,
              reserved.count == keys.count + 1, keys.allSatisfy({ page["state"]?[$0] == .string("") }),
              page["state"]?[show]?.boolValue != nil,
              reserved.allSatisfy({ page["configuration"]?["properties"]?[$0] == nil }),
              actions.count <= 24, Set(actions).count == actions.count, Set(actions).isSubset(of:declared)
        else { throw invalid }
        if let version {
            guard version.fields.count == 2, fill.contains(version.open) else { throw invalid }
        }
        if let append {
            guard fields.contains(append.target), reset.contains(append.labels),
                  append.labels != selection?.id, append.target != selection?.target else { throw invalid }
        }
        if let selection {
            guard fields.contains(selection.target), reset.contains(selection.id),
                  page["dataSources"]?.arrayValue?.contains(where:{ $0["id"] == .string(selection.source) }) == true
            else { throw invalid }
        }
        func safe(_ value: ComponentJSON) -> Bool {
            if let text = value.stringValue, text.hasPrefix("$state.") {
                return !reserved.contains(String(text.dropFirst(7)))
            }
            return value.objectValue?.values.allSatisfy(safe) != false && value.arrayValue?.allSatisfy(safe) != false
        }
        guard page["dataSources"].map(safe) != false else { throw invalid }
        var found = false, seen = Set<String>()
        func visit(_ nodes: [ComponentJSON], inside: Bool, nested: Bool) throws {
            for node in nodes {
                let kind = node["type"]?.stringValue ?? ""
                let id = node["id"]?.stringValue ?? ""
                let editor = kind == "form" && id == form
                if editor {
                    guard !found, !nested, node["visibleWhen"] == .string(show) else { throw invalid }
                    found = true
                }
                if reserved.contains(id), NativePresentation.inputs.contains(kind) || kind == "binding" {
                    guard !nested, seen.insert(id).inserted, node["action"] == nil, node["initialField"] == nil else { throw invalid }
                    if id == show {
                        guard kind == "toggle" else { throw invalid }
                    } else if let selection, id == selection.id {
                        guard inside, kind == "picker", node["source"] == .string(selection.source),
                              node["fields"] == .array([.string(selection.key),.string(selection.field)]) else { throw invalid }
                    } else {
                        guard inside, fields.contains(id), ["input","multiline"].contains(kind) else { throw invalid }
                    }
                }
                try visit(node["children"]?.arrayValue ?? [], inside:inside || editor,
                          nested:nested || ["sheet","list","table"].contains(kind))
            }
        }
        try visit(page["layout"]?.arrayValue ?? [], inside:false, nested:false)
        guard found, selection.map({ seen.contains($0.id) && seen.contains($0.target) }) != false,
              append.map({ seen.contains($0.target) }) != false else { throw invalid }
    }
}
