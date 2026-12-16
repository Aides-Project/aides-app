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
        didSet { if oldValue != fields { result = nil } }
    }
    var result: ComponentJSON?

    mutating func begin(_ action: ComponentJSON, row: ComponentJSON,
                        data: [String: ComponentJSON]) throws -> ComponentJSON {
        let previous = result
        result = nil
        guard Self.ready(action, result: previous) else { throw ComponentPage.Invalid.missingValue }
        return try ComponentPage.parameters(action, state: fields, row: row, data: data, result: previous)
    }

    static func ready(_ action: ComponentJSON, result: ComponentJSON?) -> Bool {
        func resolved(_ value: ComponentJSON) -> Bool {
            if let fields = value.objectValue { return fields.values.allSatisfy(resolved) }
            if let array = value.arrayValue { return array.allSatisfy(resolved) }
            guard let key = value.stringValue, key.hasPrefix("$result.") else { return true }
            let field = String(key.dropFirst("$result.".count))
            guard let resolved = result?[field] else { return false }
            return field != "records" || resolved.arrayValue?.isEmpty == false
        }
        return resolved(action["input"] ?? .object([:]))
    }
}

/// A page is interpreted as data. There is no URL loader, template evaluator or script bridge.
/// Validate the complete tree before rendering **or requesting any data source**.
struct ComponentPage {
    enum Invalid: LocalizedError {
        case unsupported, missingValue
        var errorDescription: String? {
            switch self {
            case .unsupported: L10n.text("Unsupported component page.")
            case .missingValue: L10n.text("Complete the required fields first.")
            }
        }
    }

    let content: ComponentJSON
    let assets: [String: ComponentJSON]
    var sources: [ComponentJSON] { content.items("dataSources") }
    var controls: [ComponentJSON] { content.items("layout") }
    var title: String { content.text("title") }

    init(_ content: ComponentJSON, assets: [String: ComponentJSON] = [:]) throws {
        func check(_ object: ComponentJSON, _ keys: Set<String>) throws {
            guard let fields = object.objectValue, Set(fields.keys).isSubset(of: keys) else { throw Invalid.unsupported }
        }
        try check(content, ["title","layout","dataSources","state","actions","navigation","configuration",
                            "emptyState","errorState","accessibility","size","refresh","target"])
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
        let allowed: Set<String> = ["stack","row","group","text","icon","image","markdown","list","table",
                                    "stat","form","input","toggle","picker","chart","calendar","code","diff",
                                    "button","navigation"]
        var count = 0
        func validate(_ node: ComponentJSON, _ depth: Int) throws {
            count += 1
            try check(node, ["type","id","title","text","source","fields","children","action","options",
                             "asset","target","visibleWhen","accessibility"])
            guard depth <= 8, count <= 200, allowed.contains(node.text("type")),
                  node["source"] == nil || ids["dataSources"]?.contains(node.text("source")) == true,
                  node["action"] == nil || ids["actions"]?.contains(node.text("action")) == true,
                  node["children"] == nil || node["children"]?.arrayValue != nil,
                  node.items("fields").count <= 24 else { throw Invalid.unsupported }
            for child in node.items("children") { try validate(child, depth + 1) }
        }
        for node in content.items("layout") { try validate(node, 0) }
        self.content = content
        self.assets = assets
    }

    func action(_ id: String) -> ComponentJSON? {
        content.items("actions").first { $0.fieldID == id }
    }

    static func parameters(_ operation: ComponentJSON, state: ComponentJSON, row: ComponentJSON,
                           data: [String: ComponentJSON] = [:], result: ComponentJSON? = nil) throws -> ComponentJSON {
        // Resolve only a single explicit reference. Payload strings returned by a service
        // are values and cannot become a second template, executable code or an operation.
        func resolve(_ value: ComponentJSON) throws -> ComponentJSON {
            if let object = value.objectValue { return try .object(object.mapValues(resolve)) }
            if let array = value.arrayValue { return try .array(array.map(resolve)) }
            guard let key = value.stringValue, key.hasPrefix("$") else { return value }
            let parts = key.components(separatedBy: ".")
            let resolved: ComponentJSON?
            switch parts.first {
            case "$row" where parts.count == 2: resolved = row[parts[1]]
            case "$state" where parts.count == 2: resolved = state[parts[1]]
            case "$result" where parts.count == 2: resolved = result?[parts[1]]
            case "$data" where parts.count == 3: resolved = data[parts[1]]?[parts[2]]
            default: throw Invalid.unsupported
            }
            guard let resolved else { throw Invalid.missingValue }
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
