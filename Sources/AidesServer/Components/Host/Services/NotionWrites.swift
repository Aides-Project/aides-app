import AidesCore
import Foundation

/// Notion has no conditional edit token. Prevent concurrent approvals from
/// racing through this host's preflight on the same selected resource.
actor NotionWrites {
    static let shared = NotionWrites()
    private var busy = Set<String>()

    func perform(_ api: NotionAPI) async throws -> CJ {
        guard busy.insert(api.resource).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(api.resource) }
        switch api.operation {
        case "createpage", "createrecord": return try await api.create()
        case "append", "editblock": return try await api.writeBlock()
        case "editproperty": return try await api.writeProperty()
        default: throw ComponentAdapterError.denied
        }
    }
}

extension NotionAPI {
    private func check(_ item: CJ) throws {
        guard let version = item["last_edited_time"]?.stringValue ?? item["version"]?.stringValue,
              !version.isEmpty, input["version"] == .string(version) else { throw ComponentAdapterError.conflict }
    }

    private func checkOld(_ row: CJ) throws {
        try check(row)
        guard row["editable"] == .bool(true), row["type"] == input["type"],
              let old = input["old"]?.stringValue, row["value"]?.stringValue?.utf8.elementsEqual(old.utf8) == true
        else { throw ComponentAdapterError.conflict }
    }

    func create() async throws -> CJ {
        let name = try required("title")
        let selected = try await (database == nil ? page() : source())
        try check(selected)
        let kind = database == nil ? "page_id" : "data_source_id"
        let titleField = database == nil ? Field(id:"title", name:"title", type:"title") :
            try field(selected, defaultTitle:true)
        let properties: CJ = .object([titleField.id:.object(["title":try titleField.encode(name)])])
        let body: CJ = .object([
            "parent":.object(["type":.string(kind),kind:.string(root)]), "properties":properties
        ])
        let created = try await send(["pages"], command: .post(body))
        let id = try validate(created, "page")
        guard id != root, created["parent"]?["type"] == .string(kind),
              created["parent"]?[kind] == .string(root) else { throw ComponentAdapterError.unknown }
        let saved = try await send(["pages",id])
        try validate(saved, "page", expected:id)
        guard saved["parent"]?["type"] == .string(kind), saved["parent"]?[kind] == .string(root),
              title(saved) == name else { throw ComponentAdapterError.unknown }
        if database != nil { _ = try record(saved, field:titleField, expected:id) }
        // Receipt only. A created page does not join the authorized resources.
        let output = row(id, title:name, type:"page", version:try saved.field("last_edited_time"), value:name)
        let latest = try await (database == nil ? page() : source())
        return result([output], status:"verified", version:try latest.field("last_edited_time"))
    }

    func writeBlock() async throws -> CJ {
        let type = try required("type"), text = try required("text")
        guard ["paragraph","to_do"].contains(type) else { throw ComponentAdapterError.invalid }
        let rich = try Field(id:"", name:"", type:"rich_text").encode(text)
        let selected = try await page()
        let id: String, parent: String
        let checked: CJ?
        if operation == "append" {
            try check(selected)
            var contents = ["rich_text":rich]
            checked = type == "to_do" ? .bool(false) : nil
            contents["checked"] = checked
            let item: CJ = .object(["object":.string("block"), "type":.string(type), type:.object(contents)])
            let body: CJ = .object(["children":.array([item])])
            let reply = try await send(["blocks",root,"children"], command:.patch(body))
            let (items, cursor) = try list(reply, limit:1)
            guard let added = items.first, cursor == nil,
                  try blockRow(added, parent:root, depth:0)?["value"] == .string(text)
            else { throw ComponentAdapterError.unknown }
            id = try validate(added,"block")
            parent = root
        } else {
            id = try required("id")
            guard Self.valid(id) else { throw ComponentAdapterError.invalid }
            let snapshot = try await tree()
            guard let ancestor = snapshot.parents[id] else { throw ComponentAdapterError.denied }
            parent = ancestor
            let current = try await send(["blocks",id])
            try validate(current, "block", expected:id)
            guard let before = try blockRow(current, parent:parent, depth:0) else { throw ComponentAdapterError.denied }
            try checkOld(before)
            checked = current[type]?["checked"]
            // Omit checked, color, children and all other fields.
            let body: CJ = .object([type:.object(["rich_text":rich])])
            let changed = try await send(["blocks",id], command:.patch(body))
            try validate(changed, "block", expected:id)
        }
        let saved = try await send(["blocks",id])
        try validate(saved, "block", expected:id)
        guard let after = try blockRow(saved, parent:parent, depth:0), after["type"] == .string(type),
              after["value"] == .string(text), saved[type]?["checked"] == checked,
              var receipt = after.objectValue else { throw ComponentAdapterError.unknown }
        receipt.removeValue(forKey:"depth")
        let latest = try await page()
        return result([.object(receipt)], status:"verified", version:try latest.field("last_edited_time"))
    }

    func writeProperty() async throws -> CJ {
        let id = try required("id"), value = try required("value")
        guard Self.valid(id) else { throw ComponentAdapterError.invalid }
        let scope = try scope()
        _ = try await NotionReferences.shared.resolve(scope + id, scope:scope)
        let selected = try await source()
        let field = try field(selected)
        let encoded = try field.encode(value)
        let previous = try await send(["pages",id])
        try checkOld(record(previous, field:field, expected:id))
        // Use the schema's stable ID, never a user-supplied display name.
        let body: CJ = .object(["properties":.object([field.id:.object([field.type:encoded])])])
        let changed = try await send(["pages",id], command:.patch(body))
        try validate(changed, "page", expected:id)
        let saved = try await send(["pages",id])
        let after = try record(saved, field:field, expected:id)
        guard after["value"] == .string(value) else { throw ComponentAdapterError.unknown }
        let latest = try await source()
        _ = try self.field(latest)
        return result([after], status:"verified", version:try latest.field("last_edited_time"))
    }
}
