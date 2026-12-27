import AidesCore
import Foundation
import Vapor

extension ResourceChoice {
    private var folder: Bool { request["folder"]?.boolValue ?? true }

    private var metric: ComponentCellMetric? {
        guard let sheet = request["sheet"]?.stringValue, let cell = request["cell"]?.stringValue else { return nil }
        return ComponentCellMetric(sheet: sheet, cell: cell)
    }

    func matches(_ binding: ComponentBinding, connection: UUID?) -> Bool {
        binding.kind == .connector && binding.area == area && binding.component == request["installation"]?.uuid?.uuidString &&
            binding.entry == request["entry"]?.text && request["connection"]?.uuid == connection &&
            Set(binding.projects) == Set(request["projects"]?.list.compactMap(\.uuid) ?? [])
    }

    /// A re-selection is an explicit grant, not an alias that follows a later
    /// replacement of the source binding, document or directory.
    private func existing(_ source: UUID, state: ServerState) throws -> (ComponentFilePin, UUID) {
        if purpose == "project" {
            guard let project = request["project"]?.uuid, let grant = state.checkFolders?[project],
                  grant.binding.id == source, grant.grantor == target, grant.workspace == workspace,
                  grant.area == area, grant.project == project else { throw Abort(.forbidden) }
            try grant.recheck()
            return try (.choose(URL(fileURLWithPath: grant.path, isDirectory: true), directory: true), source)
        }
        let binding = try state.activeBinding(source)
        guard let generation = binding.generation, let settings = state.components.settings[source],
              matches(binding, connection: settings["connection"]?.uuid) else { throw Abort(.forbidden) }
        if purpose == "directory" {
            guard let path = state.components.directories[source], settings["mcpPins"] == nil,
                  settings["directoryTarget"] == nil || settings["directoryTarget"]?.uuid == target
            else { throw Abort(.forbidden) }
            let value = try ComponentFilePin.choose(URL(fileURLWithPath: path, isDirectory: true), directory: true)
            guard value.identity == settings["directoryID"]?.text else { throw Abort(.conflict) }
            return (value, generation)
        }
        guard let grant = try HostFileSelection.grants(settings)[purpose], grant.area == area,
              grant.installation == binding.component, grant.entry == binding.entry,
              grant.binding == nil || grant.binding == binding.id, grant.metric == metric,
              grant.target == nil || grant.target == target, grant.resource == request["resource"]?.text,
              settings["resources"]?.strings.contains(grant.resource) == true,
              (grant.pin.name == nil) == folder, Set(request["actions"]?.strings ?? []).isSubset(of: grant.actions)
        else { throw Abort(.forbidden) }
        try grant.pin.withParent { _ in }
        return (grant.pin, generation)
    }

    func available(in state: ServerState) -> CJ {
        if purpose == "projectEditFolder" { return .object(["items": .array([])]) }
        if purpose == "projectEdit" {
            // Only a still-live, unused selection for this requester and
            // turn can be resumed. This never refreshes its expiry.
            let options = state.context.resourceChoices.values.compactMap { choice -> CJ? in
                guard choice.purpose == purpose, choice.requester == requester,
                      choice.target == target, choice.area == area, choice.stamp == stamp,
                      choice.request["run"] == request["run"], choice.folder == folder,
                      let pin = try? choice.resolve(purpose, device: requester, state: state)
                else { return nil }
                return .object(["reuse": .id(choice.id), "name": .string(pin.name ?? pin.root.lastPathComponent),
                                "folder": .bool(folder)])
            }
            return .object(["items": .array(options)])
        }
        let ids = purpose == "project" ? [request["previous"]?.uuid].compactMap { $0 } :
            (state.bindings ?? []).filter { $0.area == area && $0.kind == .connector }.map(\.id)
        let items: [CJ] = ids.compactMap { source in
            guard let (value, _) = try? existing(source, state: state) else { return nil }
            let name = metric == nil ? value.name ?? value.root.lastPathComponent : ""
            return .object(["reuse": .id(source), "name": .string(name), "folder": .bool(folder),
                            "actions": request["actions"] ?? .array([])])
        }
        return .object(["items": .array(items)])
    }

    mutating func select(_ ticket: UUID?, gateway: OperationGateway, state: ServerState) throws {
        let value: ComponentFilePin
        if let ticket {
            guard request["reuse"] == nil else { throw Abort(.forbidden) }
            let path = gateway.registry.data.appending(path: ticket.uuidString + ".directory")
            let local = try JSONDecoder().decode(CJ.self, from: LocalImport.read(path, limit: 8192))
            guard local["request"]?.uuid == id else { throw Abort(.forbidden) }
            try FileManager.default.removeItem(at: path)
            let raw = try local.field("path")
            guard raw.hasPrefix("/"), !raw.contains("\0") else { throw Abort(.forbidden) }
            value = try .choose(URL(fileURLWithPath: raw, isDirectory: folder), directory: folder)
            if purpose == "projectEdit" || purpose == "projectEditFolder" {
                guard local["parent"]?.stringValue == value.identity,
                      local["version"]?.stringValue == value.version,
                      let issued = TimeInterval(try local.field("issued")) else { throw Abort(.conflict) }
                let age = Date.now.timeIntervalSince1970 - issued
                guard (0..<ProjectEditChoice.lifetime).contains(age) else { throw Abort(.conflict) }
                expires = min(expires, .now + .seconds(ProjectEditChoice.lifetime - age))
            }
        } else {
            let source = try request.identifier("reuse")
            (value, sourceGeneration) = try existing(source, state: state)
        }
        let selected = value.name.map { value.root.appending(path: $0) } ?? value.root
        let workspace = gateway.registry.workspace.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
        let path = selected.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
        guard !path.hasPrefix(workspace), !workspace.hasPrefix(path), value.root.path != "/",
              metric == nil || value.name?.lowercased().hasSuffix(".xlsx") == true else { throw Abort(.forbidden) }
        if purpose == "projectEditFolder" {
            guard value.name == nil, ticket != nil, FileAction.leaf(value.root.lastPathComponent)
            else { throw Abort(.forbidden) }
        } else if purpose == "projectEdit" {
            let scope = try gateway.policy.projectEdits(run: request.identifier("run"), device: requester,
                                                       state: state, workspace: gateway.registry.workspace)
            guard scope.grant.binding.id == request["binding"]?.uuid, scope.grant.grantor == target,
                  value.identity == scope.root.identity, value.name?.lowercased() != "check.sh",
                  (value.name == nil) == folder else { throw Abort(.forbidden) }
        } else if purpose == "project" {
            projectGrant = try gateway.projectChoice(self, at: value.root.path)
        } else if purpose == "directory", ticket != nil {
            // A reused directory cannot register a new executable. For a
            // fresh selection pin the bytes now, not after a later save.
            let installation = try request.identifier("installation").uuidString
            let binding = ComponentBinding(area: area, component: installation, kind: .connector,
                                           entry: try request.field("entry"))
            let operations = state.installed?[installation]?.definition(binding)?["operations"]?.list ?? []
            var host = ComponentAdapterHost()
            host.directory = value.root
            host.resource = .object(["directoryID": .string(value.identity)])
            for op in operations where op["execution"]?["adapter"] == .string("mcp") {
                guard let name = op["execution"]?["program"]?.stringValue, programs[name] == nil,
                      let bytes = try? host.localMCPProgram(name) else { continue }
                programs[name] = ComponentAdapterHost.digest(bytes)
            }
        }
        pin = value
        status = "ready"
    }

    func resolve(_ role: String, device: UUID, state: ServerState) throws -> ComponentFilePin {
        try check(state)
        guard requester == device, status == "ready", role == purpose, let pin else { throw Abort(.forbidden) }
        if let source = request["reuse"]?.uuid {
            let (live, generation) = try existing(source, state: state)
            guard live == pin, generation == sourceGeneration else { throw Abort(.conflict) }
        }
        try pin.withParent { _ in }
        try projectGrant?.recheck()
        return pin
    }

    func grant(_ value: ComponentFilePin, binding: ComponentBinding, previous: UUID?) throws -> ComponentFileGrant {
        try ComponentFileGrant(pin: value, actions: Set(request["actions"]?.strings ?? []),
            resource: request.field("resource"), installation: binding.component, area: area, entry: binding.entry,
            binding: previous, metric: metric)
    }
}

extension ServerState {
    mutating func consumeResource(_ key: UUID, role: String, device: UUID, binding: ComponentBinding,
                                  raw: CJ, registry: ComponentRegistry) throws -> (ResourceChoice, ComponentFilePin)? {
        if let choice = context.resourceChoices[key] {
            guard choice.matches(binding, connection: raw["connection"]?.uuid),
                  choice.request["binding"]?.uuid == raw["id"]?.uuid,
                  choice.request["version"]?.intValue == raw["version"]?.intValue
            else { throw Abort(.forbidden) }
            let value = try choice.resolve(role, device: device, state: self)
            context.resourceChoices[key] = nil
            return (choice, value)
        }
        // Legacy files contain no authenticated selector. Verify the current
        // host before looking up the UUID, including during startup/revocation.
        try ResourceChoice.host(device, in: self)
        let suffix = role == "directory" ? ".directory" : ".file-grant"
        let handoff = registry.data.appending(path: key.uuidString + suffix)
        var floor = context.resourceHandoffFloor
        for id in [components.settings[binding.id]?["connection"]?.uuid, raw["connection"]?.uuid].compactMap({ $0 }) {
            try requireActiveConnection(id)
            if let changed = context.connectionHandoffFloors[id] { floor = max(floor, changed) }
        }
        guard let paired = app.devices.first(where: { $0.id == device }),
              let created = try? handoff.resourceValues(forKeys: [.creationDateKey]).creationDate,
              created >= max(paired.createdAt, floor),
              (0..<120).contains(-created.timeIntervalSinceNow)
        else { throw Abort(.forbidden) }
        return nil
    }
}
