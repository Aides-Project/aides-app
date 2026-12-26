import AidesCore
import Foundation

/// A narrow subset of an existing row editor. No client field, model-supplied
/// identifier or action parameter becomes part of a write.
struct ChatCardEdit {
    let page: ComponentBinding
    let connector: ComponentBinding
    let payload: CJ

    init(in state: ServerState, device: UUID, gesture: CJ, request: UUID) throws {
        let denied = ComponentAdapterError.denied
        let record = try state.checkedChatCard(task: gesture.identifier("task"), id: gesture.identifier("card"),
                                               device: device)
        let card = record.card
        guard !card.partial, card.expires == nil, let action = card.action,
              let index = gesture["index"]?.intValue, record.records.indices.contains(index),
              let identity = record.records[index], let revision = record.revision,
              let pageID = card.page, let workspace = state.workspaceID else { throw denied }
        let page = try state.activeBinding(pageID)
        let binding = try state.pageConnector(page)
        guard page.kind == .view, binding.id == card.binding, let package = state.installed?[page.component],
              let view = package.definition(page), view["presentationVersion"] == .int(4),
              let definition = package.definition(binding), let operations = definition["operations"]?.arrayValue,
              let allowed = state.components.settings[binding.id]?["operations"]?.strings,
              let source = operations.first(where: { $0["id"] == .string(card.operation) }),
              let read = source["execution"], read["adapter"] == .string("storage"), read["action"] == .string("list"),
              source["effects"]?.strings == ["read"], OperationEligibility.permits(source, "view"),
              let collection = read["collection"]?.stringValue,
              let editor = view["actions"]?.list.first(where: { $0["id"] == .string(action) }),
              let name = editor["operation"]?.stringValue,
              allowed.contains(name), allowed.contains(card.operation),
              let operation = operations.first(where: { $0["id"] == .string(name) }),
              let schema = operation["input"], OperationEligibility.permits(operation, "view"),
              let effects = operation["effects"]?.strings, effects.contains("update"),
              Set(effects).isSubset(of: ["create", "update"]),
              let write = operation["execution"], write["adapter"] == .string("storage"),
              write["action"] == .string("commit"), read["slot"] == write["slot"],
              write["collection"] == .string(collection) else { throw denied }

        let dataset = try state.grantedDataset(binding, execution: write)
        let row = try state.grantedRecord(binding, slot: read["slot"]?.stringValue,
                                          collection: collection, id: identity.id, version: identity.version)
        let sources = view["dataSources"]?.list.filter { $0["operation"] == source["id"] } ?? []
        guard dataset.revision == revision, row["status"] == .string("open"),
              dataset.records[collection]?.first(where: { $0["id"] == .string(identity.id) }) == row,
              sources.count == 1, let sourceID = sources.first?["id"]?.stringValue,
              let sourceSchema = source["input"] else { throw ComponentAdapterError.conflict }
        // Respect the View's own list filter, projection and page boundary.
        // This is a read of the same granted snapshot, never a new Agent call.
        let arguments = sources[0]["input"] ?? .object([:])
        try ComponentSchema.check(arguments, sourceSchema)
        let visible = try dataset.query(read, input: arguments)
        guard visible["items"]?.list.contains(row) == true else { throw denied }
        let changed = try Self.completedRow(row, displayed: card.rows[index], view: view,
                                             source: sourceID, editor: editor)
        let input = CJ.object(["revision": .int(revision), "records": .array([changed])])
        try ComponentSchema.check(input, schema)
        guard try JSONEncoder().encode(input).count <= 8192 else { throw ComponentAdapterError.limit }
        self.page = page
        connector = binding
        var fields: [String:CJ] = [
            "action": .string("invoke"), "requestID": .id(request), "workspaceID": .id(workspace),
            "binding": .id(page.id), "area": .id(page.area), "version": .int(page.version),
            "presentationVersion": .int(4), "hostCapabilities": HostCapability.advertisement,
            "readOnly": .bool(false), "source": .string(action), "operation": .string(name),
            "input": input, "chatGesture": gesture
        ]
        // checkedChatCard verified this request against the original chat.
        fields["project"] = state.context.requests[record.task]?.scope.projectID.map(CJ.id)
        payload = .object(fields)
    }

    /// Only plain, always-visible row fields can be reconstructed. Any other
    /// editor (including dynamic options or hidden state) needs the full View.
    static func completedRow(_ row: CJ, displayed: [String:CJ], view: CJ,
                             source: String, editor: CJ) throws -> CJ {
        let denied = ComponentAdapterError.denied
        guard var fields = row.objectValue, fields["status"] == .string("open"),
              view["navigation"]?["editor"] == nil,
              let table = view["layout"]?.list.first(where: {
                  $0["type"] == .string("table") && $0["source"] == .string(source) &&
                  $0["visibleWhen"] == nil && $0["itemsKey"] == nil
              }), let children = table["children"]?.arrayValue,
              children.contains(where: {
                  $0["type"] == .string("button") && $0["action"] == editor["id"] && $0["visibleWhen"] == nil
              }) else { throw denied }
        var mappings = ["id": CJ.string("$row.id"), "version": .string("$row.version")]
        var keys = Set<String>()
        for field in children where field["type"] != .string("button") {
            guard let key = field["initialField"]?.stringValue, let control = field["id"]?.stringValue,
                  field["source"] == nil, field["visibleWhen"] == nil, field["action"] == nil,
                  field["children"] == nil, keys.insert(control).inserted, mappings[key] == nil,
                  let original = fields[key], displayed["items." + key] == original,
                  let value = original.stringValue else { throw denied }
            if key == "status" {
                guard field["type"] == .string("segmented"),
                      field["options"]?.strings == ["open", "done"] else { throw denied }
            }
            switch field["type"]?.stringValue {
            case "date":
                try ComponentSchema.check(original, .object(["type": .string("string"), "format": .string("date")]))
            case "input":
                if field["required"] == .bool(true) && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw denied
                }
            case "segmented", "picker":
                guard field["options"]?.strings.contains(value) == true else { throw denied }
            default: throw denied
            }
            mappings[key] = .string("$state." + control)
        }
        guard Set(mappings.keys) == Set(fields.keys),
              editor["input"] == .object(["revision": .string("$data." + source + ".revision"),
                                          "records": .array([.object(mappings)])]) else { throw denied }
        fields["status"] = .string("done")
        return .object(fields)
    }

    /// Verify the actual stored row before either the dataset or its receipt
    /// is published. Throwing rolls back both in the same store transaction.
    static func verify(_ set: ComponentDataset, execution: CJ, input: CJ, result: CJ) throws {
        guard let before = input["revision"]?.intValue, before < Int.max,
              result["changed"] == .int(1), result["revision"] == .int(before + 1),
              let expected = input["records"]?.list.first, let version = expected["version"]?.intValue,
              version < Int.max, expected["status"] == .string("done"),
              let key = execution["collection"]?.stringValue,
              let stored = set.records[key]?.first(where: { $0["id"] == expected["id"] }),
              stored["version"] == .int(version + 1) else { throw ComponentAdapterError.conflict }
        try set.verifyAgentChange(execution, input: input, result: result)
    }
}
