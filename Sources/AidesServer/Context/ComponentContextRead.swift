import AidesCore
import Foundation

/// A lookup handle names one operation on one binding. No account, script,
/// endpoint, raw configuration or installation identifier is sent to the model.
struct ComponentContextRead: Sendable {
    let binding: ComponentBinding
    let id: String
    let handle: String
    let title: String
    let parameters: String
    let revision: Int?

    var location: SourceLocation { .init(binding.id, version:binding.version, position:id) }
    var dependency: SourceUse { .operation(location, revision) }

    static func available(_ binding: ComponentBinding, package: InstalledComponent,
                          state: ServerState, basis: TaskBasis, offset: Int) throws -> [Self] {
        guard let settings = state.components.settings[binding.id],
              !binding.manual, binding.kind == .connector, basis.target.provider.isLocal,
              basis.operationGrants?[binding.id.uuidString] == (try TaskBasis.fingerprint(settings)),
              let definition = package.definition(binding) else { return [] }
        if let expiry = settings["expires"] {
            guard let seconds = expiry.intValue, Double(seconds) > Date.now.timeIntervalSince1970 else { return [] }
        }
        let dataset = settings["dataset"]?.uuid.flatMap { state.components.datasets[$0] }
        if let dataset {
            guard dataset.area == binding.area, definition["datasets"]?.list.contains(dataset.definition) == true else { return [] }
        } else if settings["dataset"] != nil { return [] }
        var result: [Self] = []
        let permitted = Set(settings["operations"]?.strings ?? [])
        let declarations = definition["operations"]?.list ?? []
        for operation in declarations {
            guard let id = operation["id"]?.stringValue, permitted.contains(id),
                  operation["availability"]?.strings.contains("agent") == true,
                  operation["effects"]?.strings == ["read"], operation["connection"] == nil,
                  let execution = operation["execution"] else { continue }
            switch execution["adapter"]?.stringValue {
            case "storage":
                guard dataset != nil, ["list","summary","get"].contains(execution["action"]?.text) else { continue }
            case "javascript":
                let reads = execution["reads"]?.strings ?? []
                guard reads.allSatisfy({ name in
                    permitted.contains(name) && dataset != nil && declarations.contains { child in
                        child["id"] == .string(name) && child["effects"]?.strings == ["read"] &&
                        child["availability"]?.strings.contains("script") == true &&
                        child["execution"]?["adapter"] == .string("storage") &&
                        ["list","summary","get"].contains(child["execution"]?["action"]?.text)
                    }
                }) else { continue }
            default: continue
            }
            let label = settings["name"]?.stringValue ?? package.manifest.name
            let title = String((label + " · " + (operation["name"]?.text ?? id)).prefix(160))
            let schema = operation["input"]
            let keys = schema?["properties"]?.objectValue ?? [:]
            let fields = keys.keys.sorted().prefix(16).map { key in
                let required = schema?["required"]?.strings.contains(key) == true
                return key + (required ? ":" : "?:") + (keys[key]?["type"]?.text ?? "")
            }
            result.append(.init(binding:binding, id:id, handle:"o" + String(offset + result.count + 1),
                title:title, parameters:String(fields.joined(separator:",").prefix(240)), revision:dataset?.revision))
        }
        return result
    }
}

extension TurnCatalog {
    func operation(_ location: SourceLocation) throws -> ComponentContextRead {
        guard let operation = operations.first(where:{ $0.location == location }) else {
            throw StorageError("A component permission changed. Review the binding before continuing.")
        }
        return operation
    }
}
