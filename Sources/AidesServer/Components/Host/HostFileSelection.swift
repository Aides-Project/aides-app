import AidesCore
import Foundation

enum HostFileSelection {
    static let roles = ["source", "output"]

    static func grants(_ settings: CJ) throws -> [String:ComponentFileGrant] {
        guard let value = settings["fileGrants"] else { return [:] }
        return try JSONDecoder().decode([String:ComponentFileGrant].self, from: JSONEncoder().encode(value))
    }

    static func visible(_ settings: CJ) -> CJ? {
        guard let values = try? grants(settings), !values.isEmpty else { return nil }
        return .object(values.mapValues { grant in
            if grant.metric != nil {
                return .object(["resource":.string(grant.resource), "actions":.array([.string("metric")])])
            }
            return .object(["name":.string(grant.pin.name ?? grant.pin.root.lastPathComponent),
                     "resource":.string(grant.resource), "actions":.array(grant.actions.sorted().map(CJ.string))])
        })
    }

    static func edit(_ raw: CJ, prior: CJ, binding: ComponentBinding, registry: ComponentRegistry,
                     fields: inout [String:CJ], metricResource: String? = nil, target: UUID? = nil,
                     selected: [String:ComponentFileGrant] = [:]) throws {
        var values = try grants(prior)
        let tokens = raw["fileTokens"]?.objectValue ?? [:]
        let removed = Set(raw["revokeFiles"]?.strings ?? [])
        guard Set(tokens.keys).isSubset(of: roles), removed.isSubset(of: roles),
              removed.isDisjoint(with: tokens.keys) else { throw ComponentAdapterError.invalid }
        for role in removed { values[role] = nil }
        for (role, token) in tokens {
            guard let key = token.uuid else { throw ComponentAdapterError.invalid }
            let grant: ComponentFileGrant
            if let resolved = selected[role] {
                grant = resolved
            } else {
                let url = registry.data.appending(path: key.uuidString + ".file-grant")
                let data = try LocalImport.read(url, limit: 16384)
                try FileManager.default.removeItem(at: url)
                grant = try JSONDecoder().decode(ComponentFileGrant.self, from: data)
            }
            let pin = grant.pin
            let selected = pin.name.map { pin.root.appending(path: $0) } ?? pin.root
            let workspace = registry.workspace.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
            let path = selected.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
            let actions: Set<String> = role == "output" ? ["create"] : ["list","read","move","update","delete","transfer"]
            guard !path.hasPrefix(workspace), !workspace.hasPrefix(path), pin.root.path != "/",
                  grant.installation == binding.component, grant.area == binding.area, grant.entry == binding.entry,
                  grant.binding == raw["id"]?.uuid, (0..<120).contains(-grant.issued.timeIntervalSinceNow),
                  !grant.actions.isEmpty, grant.target == nil,
                  role != "output" || pin.name == nil,
                  !grant.actions.contains("transfer") || grant.actions.contains("read"),
                  !grant.resource.isEmpty, fields["resources"]?.strings.contains(grant.resource) == true,
                  try ComponentFilePin.choose(selected, directory: pin.name == nil) == pin
            else { throw ComponentAdapterError.denied }
            if let metric = grant.metric {
                guard target != nil, metricResource == grant.resource, metric.isValid,
                      role == "source", grant.actions == ["metric"], pin.version != nil,
                      pin.name?.lowercased().hasSuffix(".xlsx") == true,
                      (1...FormatRegistration.maxBytes).contains(pin.size) else { throw ComponentAdapterError.denied }
            } else {
                guard metricResource == nil, grant.actions.isSubset(of: actions) else { throw ComponentAdapterError.denied }
            }
            // Seal even a new binding (no ID at picker time) to the final host and connector.
            values[role] = ComponentFileGrant(pin: pin, actions: grant.actions, resource: grant.resource,
                installation: grant.installation, area: grant.area, entry: grant.entry, binding: binding.id,
                issued: grant.issued, metric: grant.metric, target: target)
        }
        if !values.isEmpty {
            if let metricResource {
                guard values.count == 1, values["source"]?.metric != nil,
                      fields["resources"] == .array([.string(metricResource)]) else { throw ComponentAdapterError.denied }
            }
            fields["fileGrants"] = try CJ.encoding(values)
        } else {
            fields["fileGrants"] = nil
        }
    }
}
