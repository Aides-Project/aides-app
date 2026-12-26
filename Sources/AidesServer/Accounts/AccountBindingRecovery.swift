import AidesCore
import Foundation

extension ServerState {
    private func recoveryIssue(_ choice: AccountRecovery.Choice, prior: HostAccount,
                               account: HostAccount) -> String? {
        guard choice.enabled else { return "disabled" }
        if account.declaration == DriveUse.view { return "resource" }
        guard let binding = bindings?.first(where:{ $0.id == choice.id }),
              binding.kind == .connector, binding.component == account.installation.uuidString,
              binding.entry == account.entry, choice.matches(binding,state:self), bindingInTime(binding.id),
              componentsAllowed(binding), app.areas.contains(where:{ $0.id == binding.area }),
              binding.projects.allSatisfy({ id in app.projects.contains { $0.id == id && $0.areaID == binding.area } }),
              let settings = components.settings[binding.id], settings["connection"]?.uuid == account.id,
              let definition = installed?[binding.component]?.definition(binding),
              let allowed = settings["operations"]?.strings, !allowed.isEmpty
        else { return "changed" }
        // Host file grants require an explicit new selection rather than
        // inferring an unchanged local root from an identical path.
        guard settings["directoryID"] == nil, settings["fileGrants"] == nil,
              components.directories[binding.id] == nil else { return "resource" }
        for name in allowed {
            guard let op = definition["operations"]?.list.first(where:{ $0["id"] == .string(name) }),
                  (try? checkConnection(try CJ.encoding(account),id:account.id,operation:op,definition:definition)) != nil,
                  (try? ServiceSourceGrant.validateSelection(settings,operation:op,entry:account.entry)) != nil,
                  AccountRecovery.permits(op,old:prior.scopes,new:account.scopes,agent:binding.eligible,
                    standard:oauthIdentity(account.entry)?.profile)
            else { return "scope" }
        }
        return nil
    }

    /// Re-enable only the selected connectors. A page can follow its original
    /// connector only if it, too, is unchanged and still enabled. Its revision
    /// advances to invalidate open forms and pending requests. Never recreate
    /// a removed binding, rule, approval, or background job.
    private mutating func restore(_ choice: AccountRecovery.Choice) throws {
        guard var binding = bindings?.first(where:{ $0.id == choice.id }) else {
            throw ComponentAdapterError.conflict
        }
        binding.enabled = true
        try bind(binding)
        let connector = try activeBinding(binding.id)
        for (pageID,version) in choice.pages {
            guard let page = bindings?.first(where:{ $0.id == pageID && $0.enabled && $0.version == version }),
                  [.view,.widget].contains(page.kind), var fields = components.settings[pageID]?.objectValue,
                  fields["connector"]?.uuid == connector.id, fields["connectorVersion"]?.intValue == choice.version
            else { continue }
            fields["connectorVersion"] = .int(connector.version)
            components.settings[pageID] = .object(fields)
            _ = try pageConnector(page)
            try bind(page)
        }
    }

    mutating func accountRecovery(_ payload: CJ, device: UUID, registry: ComponentRegistry,
                                  host: Host, revision: Int, provider: OAuthProvider?) throws -> CJ {
        let id = try payload.identifier("connection")
        let commit = payload["action"] == .string("restoreBindings")
        guard contextRevision == revision, workspaceID != nil, workspaceID == payload["workspaceID"]?.uuid,
              let link = accounts.links[id] else { throw ComponentAdapterError.conflict }
        try requirePairedDevice(device)
        let trusted = accounts.identities[link.account]?.proof != nil
        let empty: CJ = .object(["verified":.bool(trusted),"choices":.array([])])
        guard let value = link.recovery, value["replacement"] != nil, accountState(id) == .active else {
            if commit { throw ComponentAdapterError.denied }
            return empty
        }
        let recovery = try AccountRecovery(from:value)
        let prior = try HostAccount.decode(recovery.row)
        guard trusted, let row = components.connections[id], let account = try? HostAccount.decode(row),
              account.id == id, account.id == prior.id, account.generation == recovery.replacement,
              AccountRecovery.sameSubject(prior,account,proof:accounts.identities[link.account]?.proof),
              account.method == "oauth",
              account.installation == prior.installation, account.entry == prior.entry,
              account.declaration == prior.declaration, account.origin == prior.origin,
              account.owner == prior.owner, account.workspace == prior.workspace,
              let package = installed?[account.installation.uuidString], package.generation != nil,
              package.generation == recovery.installationGeneration
        else { throw ComponentAdapterError.conflict }
        try account.validateOwner(in:self)
        try account.validateAuthorization(in:self)
        try package.requireClient(payload)
        try registry.verifyContents(package)
        let secret = try HostAccountVault(host:host).read(account)
        guard secret.refreshPending != true, !secret.expired || secret.refresh != nil,
              let provider, let proof = try OAuthIdentityChoice.proof(account,secret:secret,provider:provider),
              proof == accounts.identities[link.account]?.proof else { throw ComponentAdapterError.unavailable }
        try provider.requireCurrent(for:account,in:self)
        var choices = [CJ]()
        var allowed = [UUID:AccountRecovery.Choice]()
        for choice in recovery.choices {
            let issue = recoveryIssue(choice,prior:prior,account:account)
            if issue == nil { allowed[choice.id] = choice }
            choices.append(.object(["id":.id(choice.id),"area":.id(choice.area),
                                    "reason":.string(issue ?? "available")]))
        }
        if !commit {
            return .object(["verified":.bool(true),"choices":.array(choices),
                            "added":.array(account.scopes.subtracting(prior.scopes).sorted().map(CJ.string)),
                            "lost":.array(prior.scopes.subtracting(account.scopes).sorted().map(CJ.string))])
        }
        guard let requested = payload["bindings"]?.arrayValue else { throw ComponentAdapterError.invalid }
        let selected = Set(requested.compactMap(\.uuid))
        guard selected.count == requested.count, selected.isSubset(of:allowed.keys) else {
            throw ComponentAdapterError.denied
        }
        try editContext(revision,device:device)
        for choice in recovery.choices where selected.contains(choice.id) {
            try restore(choice)
        }
        // Empty is an explicit decision to leave every old binding off.
        accounts.links[id]?.recovery = nil
        return .object(["restored":.int(selected.count)])
    }
}

extension OperationGateway {
    func recoverBindings(_ p: CJ, device: UUID, service: AidesService) async throws -> CJ {
        try p.fields("action workspaceID revision connection hostCapabilities bindings","recovery")
        let state = await service.store.snapshot()
        let scope = try policy.page(device,in:state)
        guard p["workspaceID"]?.uuid == scope.workspace, service.host.directory == registry.workspace,
              let revision = p["revision"]?.intValue else { throw ComponentAdapterError.denied }
        if p["action"] == .string("reauthorizationImpact") {
            let id = try p.identifier("connection")
            return try await service.store.inspect { current,_ in
                guard try policy.page(device,in:current) == scope, revision == current.contextRevision,
                      let link = current.accounts.links[id], !link.paused,
                      current.accounts.identities[link.account]?.paused == false else {
                    throw ComponentAdapterError.conflict
                }
                var counts = try current.accountCleanupImpact([id],removing:false).objectValue ?? [:]
                counts["revision"] = nil
                return .object(counts)
            }
        }
        let provider: OAuthProvider?
        if let id = p["connection"]?.uuid, let row = state.components.connections[id],
           let grant = try? HostAccount.decode(row), grant.id == id {
            provider = await OAuthCoordinator.current.profile(for:grant,in:state)
        } else { provider = nil }
        if p["action"] == .string("recoveryPreview") {
            return try await service.store.inspect { current,_ in
                guard try policy.page(device,in:current) == scope else { throw ComponentAdapterError.denied }
                var snapshot = current
                return try snapshot.accountRecovery(p,device:device,registry:registry,host:service.host,
                                                    revision:revision,provider:provider)
            }
        }
        return try await service.store.update { current in
            guard try policy.page(device,in:current) == scope else { throw ComponentAdapterError.denied }
            return try current.accountRecovery(p,device:device,registry:registry,host:service.host,
                                               revision:revision,provider:provider)
        }
    }
}
