import AidesCore
import Foundation

extension ComponentDataset {
    /// The host can search a local collection without exposing its connector,
    /// scripts or operations to a cloud model. This covers only a declared
    /// read for the agent, never an external or resource-mediated operation.
    static func permitsOrdinaryLookup(_ operation: CJ) -> Bool {
        guard let call = operation["execution"], call["adapter"] == .string("storage"),
              ["list", "get"].contains(call["action"]?.text ?? ""),
              operation["effects"]?.strings == ["read"], operation["connection"] == nil,
              operation["resources"]?.list.isEmpty != false else { return false }
        return OperationEligibility.permits(operation, "agent")
    }

    /// Bind the default to the initial local grant, not merely to the schema,
    /// installation name or operation. Changing or re-saving a binding retires
    /// that default. Never infer it on startup, repair, import or reattachment.
    func ordinaryLookupScope(_ binding: ComponentBinding, in state: ServerState) throws -> String? {
        guard let workspace = state.workspaceID, let manager, manager == source, definition != Self.documents,
              binding.area == area, binding.component == manager.uuidString, binding.kind == .connector,
              !binding.manual, !binding.eligible, binding.projects.isEmpty, binding.generation != nil,
              let package = state.installed?[binding.component], package.installation == manager,
              let generation = package.executionGeneration ?? package.generation,
              let settings = state.components.settings[binding.id], let keys = settings.objectValue?.keys,
              Set(keys).isSubset(of: ["operations","configuration","timeZone","slots","dataset"]),
              let key = definition["id"]?.stringValue, let grant = settings["slots"]?[key],
              grant["dataset"]?.uuid == id, grant["permissions"]?.strings.contains("read") == true
        else { return nil }
        return try TaskBasis.fingerprint([
            "ordinary-record-lookup-v1", workspace.uuidString, area.uuidString, id.uuidString,
            manager.uuidString, generation.uuidString, TaskBasis.fingerprint(definition),
            TaskBasis.fingerprint(binding), TaskBasis.fingerprint(settings)
        ])
    }
}

extension ServerState {
    /// Only used in the first activation transaction after saveBinding and
    /// verification. The signed review does not grant permission for any turn.
    mutating func initializeOrdinaryRecordLookup(_ row: CJ, binding: ComponentBinding, created: Set<UUID>) throws {
        guard row["history"] == .string("first"), row["binding"] == nil, binding.version == 1,
              let settings = components.settings[binding.id] else { return }
        for resource in row["resources"]?.list ?? [] where resource["ordinaryRecordLookup"] == .bool(true) {
            guard resource["create"] == .bool(true), resource["type"] == .string("dataset"),
                  let key = resource["key"]?.stringValue, let id = settings["slots"]?[key]?["dataset"]?.uuid,
                  created.contains(id), let data = components.datasets[id], data.id == id,
                  data.revision == 0, data.externalRecords == nil, data.records.isEmpty, data.documentIDs.isEmpty,
                  data.ordinaryRecordScope == nil, let scope = try data.ordinaryLookupScope(binding, in: self)
            else { throw ComponentAdapterError.conflict }
            components.datasets[id]?.ordinaryRecordScope = scope
        }
    }
}
