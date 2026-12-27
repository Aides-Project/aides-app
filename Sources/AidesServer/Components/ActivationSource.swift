import AidesCore
import Foundation
import Vapor

/// A selector is a second, user-initiated stage after membership. Only its
/// choices are projected onto the server-built binding. It never supplies a
/// manager, slot, grant, file path, cloud eligibility or a caller identity.
struct ActivationSource {
    let binding: ComponentBinding
    let settings: CJ
    let files: [String:ComponentFileGrant]
    let directory: Bool
    let ticket: AppleSourceChoice?

    static func selection(_ request: CJ, entry: String) throws -> CJ? {
        guard let sources = request["intent"]?["sources"] else { return nil }
        guard let choices = sources.objectValue, choices.count == 1 else { throw Abort(.badRequest) }
        return choices[entry]
    }

    init(in state: ServerState, binding: ComponentBinding, source: CJ?, device: UUID? = nil,
         committing: Bool = false) throws {
        var binding = binding
        if source != nil { binding.enabled = true }
        self.binding = binding
        let prior = state.components.settings[binding.id] ?? .object([:])
        var grants = try HostFileSelection.grants(prior)
        var hasDirectory = prior["directoryID"] != nil && prior["directoryTarget"]?.uuid == state.devices?.host
            && state.components.directories[binding.id] != nil
        guard let source else {
            settings = prior
            files = grants
            directory = hasDirectory
            ticket = nil
            return
        }
        guard let device else { throw Abort(.forbidden) }
        try state.requirePairedDevice(device)
        try state.requireMember(binding.component, in: binding.area)
        try source.fields("kind entry installation area id version enabled projects eligible manual expires operations resources connection githubRepository directoryToken fileTokens revokeFiles revokeDirectory appleTicket appleCloud", "source")
        let existing = state.bindings?.first { $0.id == binding.id }
        if let existing {
            guard existing.version == binding.version, existing.generation == binding.generation,
                  state.activationRepair(existing, resume: true).issue == nil else { throw Abort(.conflict) }
        }
        guard source["kind"] == .string("connector"), source["entry"] == .string(binding.entry),
              source["installation"] == .string(binding.component), source["area"]?.uuid == binding.area,
              source["enabled"] == .bool(true), source["id"] == existing.map({ .id($0.id) }),
              source["version"] == existing.map({ .int($0.version) }),
              source["expires"] == prior["expires"],
              (source["projects"] ?? .array([])) == .array(binding.projects.map(CJ.id)),
              (source["eligible"] ?? .bool(false)) == .bool(binding.eligible),
              source["manual"] == nil || source["manual"] == .bool(binding.manual),
              source["appleCloud"] == nil || source["appleCloud"] == .bool(false),
              source["connection"] == nil || source["connection"]?.uuid != nil,
              source["githubRepository"] == nil || source["connection"] != nil,
              source["revokeDirectory"] == nil || source["revokeDirectory"]?.boolValue != nil
        else { throw Abort(.forbidden) }
        for key in ["operations", "resources", "revokeFiles"] where source[key] != nil {
            guard let items = source[key]?.arrayValue, let names = source[key]?.strings,
                  Set(names).count == items.count, names.allSatisfy({
                      !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.utf8.count <= 1024 &&
                      $0.rangeOfCharacter(from:.controlCharacters) == nil
                  }) else { throw Abort(.badRequest) }
        }
        guard let operations = source["operations"]?.strings, !operations.isEmpty else { throw Abort(.badRequest) }
        // A change of source must never inherit eligibility for sending its
        // data to a model. Changes to that preference use the full editor.
        guard !binding.eligible else { throw Abort(.forbidden) }
        _ = try state.dropboxChoiceKey(source,binding:binding,device:device)
        if let product = GoogleOfficeFile(rawValue:binding.entry) {
            _ = try state.officeChoiceKey(source.objectValue ?? [:],binding:binding,product:product,
                                          device:device,committing:committing)
        }
        if let id = source["connection"]?.uuid {
            guard let row = state.components.connections[id], row["entry"] == source["entry"],
                  row["installation"] == source["installation"] else { throw Abort(.forbidden) }
            try state.requireActiveConnection(id)
            if binding.entry == GoogleDrivePurpose.view.rawValue {
                guard let item = source["resources"]?.strings.first, source["resources"] == .array([.string(item)])
                else { throw Abort(.forbidden) }
                let account = try HostAccount.decode(row)
                try GoogleDriveService.requireView(account)
                let key = try GoogleDriveChoiceLease.key(in:state,account:account,device:device,area:binding.area,id:item)
                guard let lease = state.context.driveChoices[key], lease.expires > .now,
                      lease.directory || Set(operations).isDisjoint(with:["read","upload"])
                else { throw Abort(.forbidden) }
            }
        }

        func choice(_ raw: CJ, role: String) throws -> ResourceChoice {
            guard let key = raw.uuid, let value = state.context.resourceChoices[key],
                  value.status == "ready", value.requester == device, value.purpose == role, value.pin != nil,
                  value.matches(binding,connection:source["connection"]?.uuid),
                  value.request["binding"] == source["id"], value.request["version"] == source["version"]
            else { throw Abort(.forbidden) }
            try value.check(state)
            return value
        }
        let revoked = Set(source["revokeFiles"]?.strings ?? [])
        let tokens = source["fileTokens"]?.objectValue ?? [:]
        guard source["fileTokens"] == nil || source["fileTokens"]?.objectValue != nil,
              Set(tokens.keys).isSubset(of:HostFileSelection.roles), revoked.isSubset(of:HostFileSelection.roles),
              revoked.isDisjoint(with:tokens.keys) else { throw Abort(.badRequest) }
        for role in revoked { grants[role] = nil }
        for (role, token) in tokens {
            let proposed = try choice(token, role:role)
            guard let pin = proposed.pin else { throw Abort(.forbidden) }
            grants[role] = try proposed.grant(pin, binding:binding, previous:existing?.id)
        }
        if let token = source["directoryToken"] {
            guard source["revokeDirectory"] != .bool(true) else { throw Abort(.badRequest) }
            _ = try choice(token,role:"directory")
            hasDirectory = true
        } else if source["revokeDirectory"] == .bool(true) { hasDirectory = false }
        if let raw = source["appleTicket"] {
            guard let key = raw.uuid, let choice = state.context.appleChoices[key],
                  choice.invocation.origin == device, choice.scope == AppleSourceScope.project(source),
                  choice.result?.value != nil else { throw Abort(.forbidden) }
            try choice.check(state,committing:committing)
            ticket = choice
        } else {
            guard prior["apple"] == nil else { throw Abort(.conflict) }
            ticket = nil
        }
        settings = source
        files = grants
        directory = hasDirectory
    }
}

extension ServerState {
    func activationSource(_ request: CJ, device: UUID, package: InstalledComponent, entry: String,
                          definition: CJ, existing: ComponentBinding?, operations: Set<String>) throws -> CJ? {
        let source = try ActivationSource.selection(request,entry:entry)
        let all = definition["operations"]?.list ?? []
        guard all.contains(where: ActivationSource.requiresChoice) else {
            guard source == nil else { throw Abort(.badRequest) }
            return nil
        }
        let area = try request.identifier("area")
        let binding = existing ?? ComponentBinding(area:area,component:package.storageKey,kind:.connector,entry:entry)
        guard binding.area == area, binding.component == package.storageKey, binding.entry == entry,
              binding.kind == .connector else { throw Abort(.forbidden) }
        if let source {
            guard Set(source["operations"]?.strings ?? []) == operations,
                  operations.isSubset(of:all.compactMap({ $0["id"]?.stringValue })) else { throw Abort(.conflict) }
            let selected = all.filter { operations.contains($0["id"]?.text ?? "") }
            guard selected.contains(where:ActivationSource.requiresChoice),
                  source["connection"] == nil || selected.contains(where:{ $0["connection"] != nil }),
                  source["appleTicket"] == nil || selected.contains(where:{ AppleHost.matches($0["execution"]) }),
                  source["fileTokens"] == nil || selected.contains(where:{
                      ["file","format","model","system"].contains($0["execution"]?["capability"]?.text ?? "") ||
                      $0["resources"]?.strings.contains("attachments") == true
                  }),
                  source["directoryToken"] == nil || selected.contains(where:{
                      ["cli","files","mcp"].contains($0["execution"]?["adapter"]?.text ?? "") ||
                      $0["execution"]?["capability"] == .string("command")
                  }) else { throw Abort(.forbidden) }
        }
        let access = try ActivationSource(in:self,binding:binding,source:source,device:device)
        var pending: [String:String] = [:]
        for op in all {
            guard let id = op["id"]?.stringValue, operations.contains(id) else { continue }
            pending[id] = access.missing(op, definition:definition, in:self)
        }
        let ready = operations.subtracting(pending.keys)
        let status = !ready.isEmpty ? "ready" : existing != nil ? "review" :
            pending.values.contains("unavailable") ? "unavailable" : "needsChoice"
        var result: [String:CJ] = ["status":.string(status),"operations":.array(ready.sorted().map(CJ.string))]
        if !pending.isEmpty {
            let order = ["unavailable","account","directory","device","resource","file","authorization"]
            result["reason"] = order.first(where:pending.values.contains).map(CJ.string)
            result["pendingOperations"] = .array(pending.keys.sorted().map(CJ.string))
            result["reasons"] = .object(pending.mapValues(CJ.string))
        }
        return .object(result)
    }

    func activationBinding(_ raw: CJ, request: CJ, device: UUID, registry: ComponentRegistry) throws -> CJ {
        let entry = try raw.field("entry")
        guard let source = try ActivationSource.selection(request,entry:entry) else { return raw }
        let installation = try raw.identifier("installation").uuidString
        let area = try raw.identifier("area")
        let existing = bindings?.first { $0.id == raw["id"]?.uuid }
        let binding = existing ?? ComponentBinding(area:area,component:installation,kind:.connector,entry:entry)
        guard raw["id"] == source["id"], raw["version"] == source["version"],
              raw["area"] == request["area"], raw["installation"] == request["installation"],
              source["area"] == raw["area"], source["installation"] == raw["installation"],
              Set(raw["operations"]?.strings ?? []) == Set(source["operations"]?.strings ?? []),
              let package = installed?[installation], let definition = package.definition(binding),
              let operations = definition["operations"]?.list, operations.contains(where:ActivationSource.requiresChoice)
        else { throw Abort(.conflict) }
        try registry.verifyContents(package)
        let access = try ActivationSource(in:self,binding:binding,source:source,device:device,committing:true)
        for op in operations where source["operations"]?.strings.contains(op["id"]?.text ?? "") == true {
            guard access.missing(op,definition:definition,in:self) == nil else { throw Abort(.forbidden) }
        }
        var fields = raw.objectValue ?? [:]
        if let prior = components.settings[binding.id] {
            for key in ["name","configuration","timeZone","slots","dataset"] where fields[key] == nil {
                fields[key] = prior[key]
            }
        }
        fields["manual"] = .bool(binding.manual)
        for (key,value) in source.objectValue ?? [:] { fields[key] = value }
        return .object(fields)
    }

    /// Check the durable grant, including resource identity on disk, after
    /// saveBinding has atomically redeemed the short-lived choices.
    func verifyActivationSource(_ binding: ComponentBinding) throws {
        guard binding.kind == .connector, let definition = installed?[binding.component]?.definition(binding),
              let settings = components.settings[binding.id] else { throw Abort(.conflict) }
        let operations = definition["operations"]?.list ?? []
        guard operations.contains(where:ActivationSource.requiresChoice) else { return }
        _ = try activeBinding(binding.id)
        let access = try ActivationSource(in:self,binding:binding,source:nil)
        if settings["directoryID"] != nil {
            guard let target = devices?.host, let path = components.directories[binding.id],
                  settings["directoryTarget"]?.uuid == target else { throw Abort(.forbidden) }
            try ResourceChoice.host(target,in:self)
            let pin = try ComponentFilePin.choose(URL(fileURLWithPath:path,isDirectory:true),directory:true)
            guard settings["directoryID"] == .string(pin.identity) else { throw Abort(.conflict) }
        }
        for grant in access.files.values {
            guard let target = grant.target, grant.binding == binding.id, grant.entry == binding.entry,
                  grant.area == binding.area, grant.installation == binding.component,
                  settings["resources"]?.strings.contains(grant.resource) == true else { throw Abort(.forbidden) }
            try ResourceChoice.host(target,in:self)
            try grant.pin.withParent { _ in }
        }
        for op in operations where settings["operations"]?.strings.contains(op["id"]?.text ?? "") == true {
            guard access.missing(op,definition:definition,in:self) == nil else { throw Abort(.forbidden) }
        }
    }
}

extension OperationGateway {
    /// Only called for a confirmed, matching preview. No network calls in
    /// activationPreview and no external picker interaction inside the store.
    func activationSourceProof(_ p: CJ, state: ServerState, device: UUID,
                               service: AidesService) async throws -> GitHubSelection? {
        guard let raw = p["intent"]?["sources"]?.objectValue?.values.first else { return nil }
        guard p["action"] == .string("activate"), p["intent"]?["sources"]?.objectValue?.count == 1,
              raw["area"] == p["area"], raw["installation"] == p["installation"] else { throw Abort(.conflict) }
        if let key = raw["appleTicket"]?.uuid {
            guard let choice = state.context.appleChoices[key], choice.invocation.origin == device,
                  choice.result?.value != nil, choice.scope == AppleSourceScope.project(raw) else { throw Abort(.forbidden) }
            try choice.check(state)
            let available = await AppleBroker.shared.devices(in:service.store)
            guard let target = available.first(where:{ $0.device == choice.invocation.target }),
                  (try? target.capabilities.permit(choice.invocation)) != nil
            else { throw Abort(.conflict,reason:"Device unavailable. Check access and reconnect.") }
        }
        if let id = raw["connection"]?.uuid {
            guard let row = state.components.connections[id] else { throw Abort(.forbidden) }
            let vault = HostAccountVault(host:service.host)
            if row["generation"] == nil {
                _ = try vault.httpKey(for:id,in:state)
                return nil
            }
            let account = try HostAccount.decode(row)
            let secret = try vault.read(account)
            if account.method == "oauth" {
                guard let provider = await OAuthCoordinator.current.profile(for:account,in:state),
                      provider.accepts(secret,for:account) else { throw Abort(.forbidden) }
                try provider.requireCurrent(for:account,in:state)
            } else if secret.expired { throw Abort(.forbidden) }
        }
        var request = p.objectValue ?? [:]
        request["action"] = .string("bind")
        request["binding"] = raw
        return try await gitHubSelection(.object(request),state:state,device:device,service:service)
    }
}
