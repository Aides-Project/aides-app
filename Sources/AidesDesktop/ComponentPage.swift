import AidesCore
import Foundation

extension ComponentJSON {
    var fieldID: String { text("id") }
    var fieldName: String { self["name"]?.stringValue ?? fieldID }
    func text(_ key: String) -> String { self[key]?.stringValue ?? "" }
    func items(_ key: String) -> [ComponentJSON] { self[key]?.arrayValue ?? [] }
    func strings(_ key: String) -> [String] { items(key).compactMap(\.stringValue) }
    func flag(_ key: String) -> Bool { if case .bool(true) = self[key] { return true }; return false }
    var printable: String {
        switch self {
        case let .string(value): value
        case .null: ""
        case .object, .array: prettyJSON
        case .number, .bool: prettyJSON
        }
    }
    var prettyJSON: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(self), as: UTF8.self)) ?? ""
    }
    func updating(_ key: String, _ value: ComponentJSON?) -> ComponentJSON {
        var fields = objectValue ?? [:]
        fields[key] = value
        return .object(fields)
    }
}

/// A review belongs to the current form only. Taking its output consumes it even
/// if validation or delivery fails, so a failed second preview cannot revive it.
struct ComponentActionForm {
    var fields: ComponentJSON = .object([:]) {
        didSet {
            if oldValue != fields {
                result = nil
                edited = edited.filter { fields[$0] == oldValue[$0] }
            }
        }
    }
    var result: ComponentJSON?
    private(set) var actionID: String?
    private(set) var submittedRow: ComponentJSON?
    private(set) var submittedFields: ComponentJSON?

    // Remember keys only. A programmatic replacement (row, file, template,
    // or host output) invalidates provenance even between two user edits.
    private(set) var edited = Set<String>()

    mutating func userEdited(_ node: ComponentJSON) {
        guard node["source"] == nil, node["initialField"] == nil,
              NativePresentation.inputs.contains(node.text("type")),
              node.text("type") != "file", !node.fieldID.isEmpty else { return }
        edited.insert(node.fieldID)
    }

    mutating func discardSubmission(on page: ComponentPage, binding: ComponentJSON) {
        var draft = page.content["state"] ?? .object([:])
        for key in edited { draft = draft.updating(key, fields[key]) }
        for (key, value) in binding["configuration"]?.objectValue ?? [:] {
            draft = draft.updating(key, value)
        }
        fields = draft
        clearSubmission()
    }

    mutating func clearSubmission() {
        result = nil
        submittedFields = nil
        submittedRow = nil
        actionID = nil
    }

    mutating func begin(_ action: ComponentJSON, row: ComponentJSON,
                        data: [String: ComponentJSON], page: ComponentPage? = nil) throws -> ComponentJSON {
        let prior = actionID.flatMap { page?.action($0) }
        let sameRow = submittedRow == row
        submittedFields = fields
        submittedRow = row
        actionID = action.fieldID
        let previous = result
        result = nil
        if let editor = page?.editor {
            guard sameRow || Self.ready(action,result:nil),
                  editor.canUse(action,row:row,previous:prior,result:previous,state:fields,data:data)
            else { throw ComponentPage.Invalid.missingValue }
        }
        guard Self.ready(action, result: previous, data:data) else { throw ComponentPage.Invalid.missingValue }
        return try ComponentPage.parameters(action, state: fields, row: row, data: data, result: previous)
    }

    static func ready(_ action: ComponentJSON, result: ComponentJSON?, data: [String:ComponentJSON]? = nil) -> Bool {
        func resolved(_ value: ComponentJSON) -> Bool {
            if let fields = value.objectValue { return fields.values.allSatisfy(resolved) }
            if let array = value.arrayValue { return array.allSatisfy(resolved) }
            guard let key = value.stringValue else { return true }
            if let data, key.hasPrefix("$data.") {
                let path = key.components(separatedBy:".")
                guard path.count == 3, let field = data[path[1]]?[path[2]] else { return false }
                return field != .null
            }
            guard key.hasPrefix("$result.") else { return true }
            let field = String(key.dropFirst("$result.".count))
            guard let resolved = result?[field], resolved != .null else { return false }
            return resolved.arrayValue?.isEmpty != true
        }
        return resolved(action["input"] ?? .object([:]))
    }
}

/// A page is interpreted as data. There is no URL loader, template evaluator or script bridge.
/// Validate the complete tree before rendering **or requesting any data source**.
struct ComponentPage {
    enum Invalid: LocalizedError {
        case unsupported, missingValue, upgrade
        var errorDescription: String? {
            switch self {
            case .upgrade: L10n.text("This page requires a newer Aides client.")
            case .unsupported: L10n.text("Unsupported component page.")
            case .missingValue: L10n.text("Complete the required fields first.")
            }
        }
    }

    let content: ComponentJSON
    let editor: PresentationEditor?
    let assets: [String: ComponentJSON]
    var sources: [ComponentJSON] { content.items("dataSources") }
    var controls: [ComponentJSON] { content.items("layout") }
    var title: String { localize(content.text("title")) }
    var emptyMessage: String? { content["emptyState"]?.stringValue.map(localize) }
    var errorMessage: String? { content["errorState"]?.stringValue.map(localize) }
    let copy: ComponentCopy
    var localized: Bool { NativePresentation.localized(content) }
    var rendersResult: Bool { content["presentationVersion"] != nil }
    func localize(_ key: String) -> String {
        localized ? copy.resolve(key) : (copy.message(key) ?? key)
    }

    init(_ content: ComponentJSON, assets: [String: ComponentJSON] = [:],
         tables: [String:ComponentJSON] = [:], preferences: [String]? = nil) throws {
        func check(_ object: ComponentJSON, _ keys: Set<String>) throws {
            guard let fields = object.objectValue, Set(fields.keys).isSubset(of: keys) else { throw Invalid.unsupported }
        }
        try check(content, Set(NativePresentation.pageFields.split(separator: " ").map(String.init)))
        do { try NativePresentation.validate(content) } catch { throw Invalid.unsupported }
        guard !content.text("title").isEmpty, !content.items("layout").isEmpty else { throw Invalid.unsupported }
        var ids = [String: Set<String>]()
        for key in ["dataSources", "actions"] {
            guard content[key] == nil || content[key]?.arrayValue != nil, content.items(key).count <= 24 else {
                throw Invalid.unsupported
            }
            for operation in content.items(key) {
                try check(operation, ["id","name","operation","input"])
                guard !operation.fieldID.isEmpty, !operation.text("operation").isEmpty,
                      operation["input"] == nil || operation["input"]?.objectValue != nil,
                      ids[key, default: []].insert(operation.fieldID).inserted else { throw Invalid.unsupported }
            }
        }
        func validate(_ node: ComponentJSON) throws {
            guard node["source"] == nil || ids["dataSources"]?.contains(node.text("source")) == true,
                  node["action"] == nil || ids["actions"]?.contains(node.text("action")) == true,
                  node["children"] == nil || node["children"]?.arrayValue != nil,
                  node.items("fields").count <= 24 else { throw Invalid.unsupported }
            for child in node.items("children") { try validate(child) }
        }
        for node in content.items("layout") { try validate(node) }
        if NativePresentation.localized(content) {
            try ComponentMessages(tables).validate(pages: [content])
            copy = ComponentCopy(tables: tables, preferences: preferences)
        } else {
            var legacy = ComponentCopy.legacy(content["translations"])
            legacy.preferences = preferences
            copy = legacy
        }
        self.content = content
        self.editor = try PresentationEditor(content)
        self.assets = assets
    }

    func resultNode(for id: String) -> ComponentJSON? {
        func match(_ nodes: [ComponentJSON]) -> ComponentJSON? {
            for node in nodes {
                if node.text("type") == "result", node.text("action") == id { return node }
                if let nested = match(node.items("children")) { return nested }
            }
            return nil
        }
        return match(controls)
    }

    func action(_ id: String) -> ComponentJSON? {
        content.items("actions").first { $0.fieldID == id }
    }

    static func parameters(_ operation: ComponentJSON, state: ComponentJSON, row: ComponentJSON,
                           data: [String: ComponentJSON] = [:], result: ComponentJSON? = nil) throws -> ComponentJSON {
        // Resolve only a single explicit reference. Payload strings returned by a service
        // are values and cannot become a second template, executable code or an operation.
        let newID = UUID().uuidString
        func resolve(_ value: ComponentJSON) throws -> ComponentJSON {
            if let object = value.objectValue { return try .object(object.mapValues(resolve)) }
            if let array = value.arrayValue { return try .array(array.map(resolve)) }
            guard let key = value.stringValue, key.hasPrefix("$") else { return value }
            let parts = key.components(separatedBy: ".")
            let resolved: ComponentJSON?
            switch parts.first {
            case "$new" where key == "$new.id": resolved = .string(newID)
            case "$row" where parts.count == 2: resolved = row[parts[1]]
            case "$state" where parts.count == 2: resolved = state[parts[1]]
            case "$result" where parts.count == 2: resolved = result?[parts[1]]
            case "$data" where parts.count == 3: resolved = data[parts[1]]?[parts[2]]
            default: throw Invalid.unsupported
            }
            guard let resolved, resolved != .null else { throw Invalid.missingValue }
            return resolved
        }
        return try resolve(operation["input"] ?? .object([:]))
    }

    static func rows(_ response: ComponentJSON?) -> [ComponentJSON] {
        guard let response else { return [] }
        if let array = response.arrayValue ?? response["items"]?.arrayValue { return Array(array.prefix(500)) }
        return response.objectValue?.isEmpty == false ? [response] : []
    }

    /// Control references resolve only within this installation. Never guess among two
    /// bound views that happen to share an entry name or cross to another account.
    static func destination(_ target: String, from current: ComponentJSON, in views: [ComponentJSON]) -> String? {
        let candidates = views.filter {
            !$0.fieldID.isEmpty && $0.flag("enabled") && $0.text("kind") == "view" &&
            $0.text("area") == current.text("area") && $0.text("installation") == current.text("installation") &&
            $0.text("entry") == target && $0.text("connector") == current.text("connector")
        }
        return candidates.count == 1 ? candidates.first?.fieldID : nil
    }
}

extension ComponentPage {
    /// Never trust a component's result title or a model-supplied document key.
    static func documentIdentity(_ row: ComponentJSON, in documents: [ComponentJSON],
                                 binding: String) -> (id: UUID, version: Int)? {
        guard let id = UUID(uuidString: row.fieldID), let version = row["version"]?.intValue,
              documents.contains(where: {
                  $0.fieldID == id.uuidString && $0.text("binding") == binding &&
                      $0["version"]?.intValue == version && $0.text("name") == row.text("name")
              }) else { return nil }
        return (id, version)
    }

    /// A committed insert consumes this draft. A preview, a no-op or a failed
    /// submission must leave the user's fields untouched.
    static func completedInsert(_ action: ComponentJSON, result: ComponentJSON?) -> Bool {
        guard let count = result?["changed"]?.intValue, count > 0,
              let records = action["input"]?["records"]?.arrayValue else { return false }
        return records.contains { $0["id"] == .string("$new.id") }
    }

    /// Changing the selected row discards that editor's draft, never the page configuration.
    static func reset(_ nodes: [ComponentJSON], in state: ComponentJSON, defaults: ComponentJSON?, row: ComponentJSON? = nil) -> ComponentJSON {
        nodes.reduce(state) { value,node in
            let editable = NativePresentation.inputs.contains(node.text("type"))
            let initial = node["initialField"]?.stringValue.flatMap { row?[$0] }
            let restored = editable ? value.updating(node.fieldID,initial ?? defaults?[node.fieldID]) : value
            return reset(node.items("children"), in:restored, defaults:defaults, row:row)
        }
    }
}
