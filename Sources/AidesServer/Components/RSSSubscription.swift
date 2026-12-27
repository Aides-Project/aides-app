import AidesCore
import Foundation

extension ServerState {
    /// A user-initiated settings edit, never a callable component operation.
    /// The gateway checks the paired device and context revision in this same
    /// transaction. The client's visible version and the server-only generation
    /// both have to match before any destructive change is staged.
    @discardableResult
    mutating func removeRSS(_ request: CJ, originalGeneration: UUID?) throws -> Set<UUID> {
        try request.fields("action revision hostCapabilities workspaceID area installation generation binding version source erase", "removeRSS")
        guard let workspaceID, request["workspaceID"]?.uuid == workspaceID,
              let installation = request["installation"]?.uuid, let generation = request["generation"]?.uuid,
              let originalGeneration, let id = request["binding"]?.uuid,
              let binding = bindings?.first(where: { $0.id == id }), binding.kind == .connector,
              binding.component == installation.uuidString, binding.area == request["area"]?.uuid,
              binding.generation == originalGeneration, binding.version == request["version"]?.intValue,
              let package = installed?[binding.component], package.generation == generation,
              let definition = package.definition(binding), let operations = definition["operations"]?.list,
              operations.contains(where: { op in
                  let execution = op["execution"]
                  return op["id"] == .string("cached") && execution?["adapter"] == .string("host") &&
                      execution?["capability"] == .string("service") && execution?["profile"]?["id"] == .string("rss")
              }), let source = request["source"]?.stringValue,
              let settings = components.settings[id], settings["resources"] == .array([.string(source)])
        else { throw ComponentAdapterError.conflict }

        if let erase = request["erase"] {
            try erase.fields("dataset revision confirmed", "erase")
            guard erase["confirmed"] == .bool(true), binding.projects.isEmpty,
                  let grant = settings["slots"]?["reading"], grant["permissions"]?.strings.contains("manage") == true,
                  let dataset = erase["dataset"]?.uuid, grant["dataset"]?.uuid == dataset
            else { throw ComponentAdapterError.denied }
            _ = try RSSSource(source)
            _ = try activeBinding(id)
            var data = try checkSlot(grant, key:"reading", binding:binding, definition:definition)
            guard data.id == dataset, data.manager == installation, data.definition["id"] == .string("reading"),
                  data.definition["version"] == .int(1), data.revision == erase["revision"]?.intValue,
                  data.revision < Int.max,
                  // Two grants to the same URL and dataset share reading history.
                  !components.settings.contains(where: { key, other in
                      key != id && Self.datasetIDs(other).contains(dataset) &&
                          other["resources"]?.strings.contains(source) == true
                  }) else { throw ComponentAdapterError.conflict }

            var removed = 0
            for (name,collection) in [("delete-mark","marks"), ("delete-feed","feeds")] {
                guard settings["operations"]?.strings.contains(name) == true,
                      let op = operations.first(where: { $0["id"] == .string(name) }),
                      op["availability"]?.strings.contains("view") == true, op["effects"]?.strings == ["delete"],
                      let execution = op["execution"], execution["adapter"] == .string("storage"),
                      execution["slot"] == .string("reading"), execution["action"] == .string("delete"),
                      execution["collection"] == .string(collection)
                else { throw ComponentAdapterError.denied }
                let rows = data.records[collection] ?? []
                let remaining = rows.filter { $0["source"] != .string(source) }
                if rows.count != remaining.count {
                    data.records[collection] = remaining
                    removed += rows.count - remaining.count
                }
            }
            if removed > 0 {
                try data.validate()
                data.revision += 1
                components.datasets[dataset] = data
            }
        }
        // Cancels pending reviews, removes schedules and H5 snapshots. Dependent
        // pages lose authority immediately, but their layout is retained.
        let revoked = detach([id])
        bindings?.removeAll { $0.id == id }
        return revoked
    }
}
