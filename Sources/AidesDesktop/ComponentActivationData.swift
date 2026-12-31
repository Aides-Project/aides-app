import AidesCore
import Foundation

/// Eligible local choices only. A schema match does not grant management of
/// another installation's data. The server rechecks this same projection.
struct ComponentActivationData: Identifiable {
    let row: ComponentJSON
    let request: ComponentJSON
    let managed: Bool
    var id: String { row.fieldID }

    init?(_ row: ComponentJSON, area: UUID?, item: ComponentJSON, spec: ComponentJSON?, documents: Bool) {
        guard let area, row.text("area") == area.uuidString, !row.flag("quarantined"),
              row.flag("documents") == documents, UUID(uuidString: row.fieldID) != nil,
              let revision = row["revision"], revision.intValue != nil else { return nil }
        self.row = row
        let scope = ComponentJSON.object(["id": .string(row.fieldID), "revision": revision])
        managed = row["manager"] == item["id"] && (documents || row["definition"] == spec)
        if documents || managed && spec != nil {
            request = scope
            return
        }
        guard let spec, let definition = row["definition"] else { return nil }
        var projection = [String: ComponentJSON]()
        for collection in spec.items("collections") {
            guard let schema = collection["schema"],
                  let source = definition.items("collections").first(where: { $0["id"] == collection["id"] })?["schema"]
            else { return nil }
            let required = Set(schema.strings("required"))
            guard required.isSubset(of: Set(source.strings("required"))) else { return nil }
            let fields = (schema["properties"]?.objectValue ?? [:]).compactMap { key, field -> String? in
                guard let original = source["properties"]?[key], !["object","array"].contains(field.text("type")),
                      ["type","format","scale","enum","minLength","maxLength","minimum","maximum"].allSatisfy({
                          original[$0] == field[$0]
                      }) else { return nil }
                return key
            }
            guard !fields.isEmpty, required.isSubset(of: Set(fields)) else { return nil }
            projection[collection.fieldID] = .array(fields.sorted().map(ComponentJSON.string))
        }
        guard !projection.isEmpty else { return nil }
        request = scope.updating("fields", .object(projection))
    }

    func title(area: String, managers: [ComponentJSON], alternatives: [Self]) -> String {
        let owner = managers.first { $0["id"] == row["manager"] }
        let prefix = String(id.prefix(8))
        let identity = alternatives.count(where: { $0.id.hasPrefix(prefix) }) > 1 ? id : prefix
        let manager = owner?.componentName ?? L10n.text("No active manager")
        let permission = managed ? L10n.text("Managed") : L10n.text("Read only")
        let duplicate = alternatives.contains { $0.id != id && $0.row.fieldName == row.fieldName }
        let name = duplicate ? row.fieldName + " (" + identity + ")" : row.fieldName
        return [name, area, manager, permission].filter { !$0.isEmpty }.joined(separator: L10n.text(", ", id: "list.separator"))
    }
}
