import Foundation

/// Data-only selection from an already authorized Agent receipt. A declaration
/// provides neither a binding nor permission to invoke its source or action.
package struct ChatSummaryDeclaration: Equatable, Sendable {
    package let mode: String
    package let connector: String?
    package let operation: String?
    package let layout: String?
    package let fields: [String]
    package let action: String?

    private static func shortID(_ value: ComponentJSON?) -> String? {
        guard let id = value?.stringValue, id.wholeMatch(of: /[a-z][a-z0-9_-]{0,63}/) != nil else { return nil }
        return id
    }

    private static func validPath(_ path: String) -> Bool {
        guard path.utf8.count <= 194 else { return false }
        let parts = path.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy {
            $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_-]{0,63}/) != nil
        }
    }

    package static func parse(_ page: ComponentJSON) throws -> [Self] {
        guard let declaration = page["chat"] else { return [] }
        let invalid = StorageError("layout: invalid chat declaration")
        guard let keys = page.objectValue?.keys,
              Set(keys).isSubset(of: NativePresentation.pageFields.split(separator: " ").map(String.init)),
              [NativePresentation.localizedVersion, NativePresentation.interactiveVersion]
                .contains(page["presentationVersion"]?.intValue ?? 0),
              let cards = declaration.arrayValue, (1...8).contains(cards.count) else { throw invalid }
        var sources = Set<String>()
        return try cards.map { card in
            guard let keys = card.objectValue?.keys, let mode = card["mode"]?.stringValue else { throw invalid }
            if mode == "entry" {
                guard keys.count == 1, cards.count == 1 else { throw invalid }
                return Self(mode: mode, connector: nil, operation: nil, layout: nil, fields: [], action: nil)
            }
            guard Set(keys).isSubset(of: ["mode","connector","operation","layout","fields","action"]),
                  mode == "summary" || mode == "temporary",
                  let connector = shortID(card["connector"]), let operation = shortID(card["operation"]),
                  sources.insert(connector + ":" + operation).inserted,
                  let layout = card["layout"]?.stringValue, ["list","table","text","chart","map"].contains(layout),
                  layout != "map" || mode == "temporary",
                  card["action"] == nil || (mode == "summary" && shortID(card["action"]) != nil),
                  let values = card["fields"]?.arrayValue, (1...12).contains(values.count) else { throw invalid }
            let fields = values.compactMap(\.stringValue)
            guard Set(fields).count == values.count, fields.allSatisfy(validPath) else { throw invalid }
            return Self(mode: mode, connector: connector, operation: operation, layout: layout,
                        fields: fields, action: card["action"]?.stringValue)
        }
    }

    /// The server additionally checks the adapter's caller policy. Folder
    /// previews can check declared availability but can never invoke the adapter.
    package static func validate(_ page: ComponentJSON, entry: ComponentJSON, caller: String, manifest: ComponentJSON,
                                 definitions: [String:ComponentJSON],
                                 permits: (ComponentJSON, String) -> Bool = { _,_ in true }) throws {
        let cards = try parse(page)
        guard !cards.isEmpty else { return }
        guard let minimum = manifest["minAidesVersion"]?.stringValue,
              try !ComponentVersion.precedes(minimum, HostCapability.chatMinimum),
              try ComponentVersion.supports(minimum) else {
            throw StorageError("version: chat requires Aides " + HostCapability.chatMinimum)
        }
        let required = (entry["requires"]?.arrayValue ?? []).compactMap(\.stringValue).filter { $0.hasPrefix("connector:") }
        let views = manifest["views"]?.arrayValue ?? []
        let connectors = manifest["connectors"]?.arrayValue ?? []
        for (index, card) in cards.enumerated() {
            let invalid = StorageError("dependency: chat/\(index)")
            if caller == "widget", card.mode == "entry" || page["target"] != nil {
                guard let target = shortID(page["target"]), views.contains(where: { $0["id"] == .string(target) })
                else { throw invalid }
            }
            if card.mode == "entry" { continue }
            guard let id = card.connector, let operation = card.operation,
                  card.mode == "temporary" || required == ["connector:" + id],
                  let path = connectors.first(where: { $0["id"] == .string(id) })?["entry"]?.stringValue,
                  let body = definitions[path], let operations = body["operations"]?.arrayValue,
                  let source = operations.first(where: { $0["id"] == .string(operation) }),
                  source["availability"]?.arrayValue?.contains(.string("agent")) == true, permits(source, "agent")
            else { throw invalid }
            // Only the native, transient map surface owns Apple Maps results.
            // Validate the entire Agent route even for offline folder previews.
            if card.layout == "map" || source["execution"]?["profile"]?["id"] == .string(MapControl.profile) {
                guard card.mode == "temporary", card.layout == "map",
                      AppleRoute.resolve(source, caller: "agent")?.profile == MapControl.profile
                else { throw invalid }
            }
            for (j, field) in card.fields.enumerated() {
                guard displayable(field, source: source, connector: body)
                else { throw StorageError("chat: \(index)/fields/\(j)") }
            }
            if let action = card.action {
                guard caller == "view",
                      let ref = page["actions"]?.arrayValue?.first(where: { $0["id"] == .string(action) }),
                      let name = shortID(ref["operation"]),
                      let op = operations.first(where: { $0["id"] == .string(name) }),
                      op["availability"]?.arrayValue?.contains(.string("view")) == true, permits(op, "view")
                else { throw invalid }
            }
        }
    }

    private static func displayable(_ path: String, source: ComponentJSON, connector: ComponentJSON) -> Bool {
        guard var shape = source["output"] else { return false }
        for (index, name) in path.components(separatedBy: ".").enumerated() {
            if shape["type"] == .string("array") {
                guard let items = shape["items"] else { return false }
                shape = items
            }
            guard shape["type"] == .string("object") else { return false }
            if let field = shape["properties"]?[name] {
                shape = field
            } else if index == 0, name == "items", source["output"]?["type"] == .string("object"),
                      shape["additionalProperties"] != .bool(false),
                      let row = storageRow(source["execution"], connector: connector) {
                shape = .object(["type": .string("array"), "items": row])
            } else { return false }
        }
        let restricted = ["credential","resource","account","dataset","reference","attachment"]
        return ["string","integer","number","boolean"].contains(shape["type"]?.stringValue ?? "")
            && !restricted.contains(shape["format"]?.stringValue ?? "")
    }

    // Only the built-in storage list adapter determines rows independently of
    // its output declaration. Never infer a field that a closed schema omitted.
    private static func storageRow(_ execution: ComponentJSON?, connector: ComponentJSON) -> ComponentJSON? {
        guard let execution, execution["adapter"] == .string("storage"), execution["action"] == .string("list"),
              let collection = execution["collection"]?.stringValue, let datasets = connector["datasets"]?.arrayValue
        else { return nil }
        let dataset: ComponentJSON?
        if let slot = execution["slot"] { dataset = datasets.first { $0["id"] == slot } }
        else { dataset = datasets.count == 1 ? datasets.first : nil }
        return dataset?["collections"]?.arrayValue?.first { $0["id"] == .string(collection) }?["schema"]
    }
}
