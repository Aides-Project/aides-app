import AidesCore
import Foundation

enum AccountHost {
    static func status(_ secret: HostAccountSecret?) -> String {
        guard let secret else { return "unavailable" }
        return secret.refreshExpired || secret.refreshPending == true || (secret.expired && secret.refresh == nil) ? "expired" : "connected"
    }

    static func execute(_ request: HostRequest) async throws -> CJ {
        guard request.action == "status", request.input == .object([:]), let host = request.host
        else { throw ComponentAdapterError.invalid }
        let account = try await request.account()
        var secret = try? HostAccountVault(host:host).read(account)
        if account.method == "oauth" || ComponentOAuthService.required(entry:account.entry,
            declaration:account.declaration,origin:account.origin,endpoint:account.endpoint) {
            let provider = await OAuthCoordinator.current.profile(for:account,in:request.store.snapshot())
            secret = secret.flatMap { provider?.accepts($0,for:account) == true ? $0 : nil }
        }
        try await request.check()
        // Local credential availability only. Never ping a provider from a
        // read-only status operation, or return names, endpoints or IDs.
        return .object(["status":.string(status(secret))])
    }
}

extension HostRequest {
    func account() async throws -> HostAccount {
        try await check()
        let state = await store.snapshot()
        try checkConnectionLease(in: state)
        guard let declaration = operation["connection"], let id = settings["connection"]?.uuid,
              let row = state.components.connections[id],
              state.components.settings[binding.id] == settings,
              try state.activeBinding(binding.id).generation == binding.generation
        else { throw ComponentAdapterError.denied }
        let account = try HostAccount.decode(row)
        try account.validateOwner(in:state)
        try account.validateAuthorization(in:state,operation:operation)
        try ServiceSourceGrant.validateSelection(settings,operation:operation,entry:account.entry)
        guard target == state.devices?.host, (credentialOwner ?? target) == account.owner,
              id == account.id, .string(account.declaration) == declaration,
              account.installation.uuidString == binding.component, account.entry == binding.entry
        else { throw ComponentAdapterError.denied }
        return account
    }

    /// Only a trusted service adapter can request the already selected grant.
    /// Callers must separately enforce the profile, destination and provider's
    /// resource identity, and re-check the lease at each network boundary.
    func accountSecret(_ principal: HostAccount, requiring scopes: Set<String>,
                       workspace: WorkspaceMCPClient.DrivePermit? = nil) async throws -> String {
        guard caller != "widget" else { throw ComponentAdapterError.unavailable }
        guard WorkspaceMCPProduct.permitsCredential(entry:principal.entry,profile:profile,
            caller:caller,capability:capability,localModel:localModel,specialized:workspace != nil)
        else { throw ComponentAdapterError.denied }
        guard ["service","sync"].contains(capability), let host, !scopes.isEmpty,
              scopes.isSubset(of:principal.scopes), try await account() == principal
        else { throw ComponentAdapterError.denied }
        let secret: HostAccountSecret
        if principal.method == "oauth" {
            // The generic REST and sync path has no exact MCP resource URL.
            // Only MCPAuthorization.bearer may release a resource-bound token.
            let provider = await OAuthCoordinator.current.profile(for:principal,in:store.snapshot())
            guard provider?.mcp == nil else { throw ComponentAdapterError.denied }
            secret = try await OAuthCoordinator.current.credential(principal,host:host,store:store,check:check)
        } else {
            secret = try HostAccountVault(host:host).read(principal)
        }
        guard !secret.expired else { throw ComponentAdapterError.unavailable }
        if HostCapability.isEcosystemProfile(profile) {
            // A paused or replaced connection must not disclose a credential
            // to an adapter resumed after refresh, even with an old lease.
            guard try await account() == principal, !principal.expired, secret.refreshPending != true,
                  try HostAccountVault(host:host).read(principal).version == secret.version
            else { throw ComponentAdapterError.denied }
        }
        try await check()
        return secret.access
    }

    /// Only after a provider has confirmed grant revocation. Never use for a
    /// timeout, an individual resource denial or an unknown mutation result.
    func invalidateAccount(_ principal: HostAccount) async throws {
        guard let host, try await account() == principal else { throw ComponentAdapterError.denied }
        let (operations, cleanup) = try await store.update { state in
            try self.checkConnectionLease(in:state)
            guard state.components.connections[principal.id] == (try CJ.encoding(principal)) else {
                throw ComponentAdapterError.conflict
            }
            try state.editContext(state.contextRevision ?? 0,device:device)
            let operations = try state.requireReauthorization(principal.id,retired:true)
            return (operations,try state.journalRevokedGrant(principal))
        }
        await ServiceApprovals.shared.invalidate(store,operations:operations)
        try await HostAccountVault(host:host).removeRevoked(principal,cleanup:cleanup,store:store)
    }
}

extension ServerState {
    /// No third-party request or credential disclosure. This checks local
    /// custody only. The actual service must still validate the remote grant.
    func accountStatus(_ id: UUID, host: Host, device: UUID, provider: OAuthProvider?) throws -> CJ {
        guard let row = components.connections[id], row["id"]?.uuid == id else { throw ComponentAdapterError.denied }
        guard accountState(id) == .active else {
            return .object(["status":.string(accountState(id).rawValue), "canRotate":.bool(false)])
        }
        let vault = HostAccountVault(host:host)
        let status: String
        let canRotate: Bool
        if row["generation"] != nil {
            let account = try HostAccount.decode(row)
            let fields = CJ.object(["scopes":row["permissions"] ?? .null,"hostCapabilities":HostCapability.advertisement])
            if account.isNextcloud {
                // This is a browser grant even though the server issues an
                // application password. Never advertise a manual secret form.
                let secret = try? vault.read(account)
                let valid = (try? account.validateOwner(in:self)) != nil &&
                    (try? account.validateAuthorization(in:self)) != nil &&
                    secret.flatMap { try? NextcloudCredential.decode($0.access,subject:account.subject) } != nil
                return .object(["status":.string(AccountHost.status(valid ? secret : nil)), "canRotate":.bool(false)])
            }
            canRotate = (try? account.rotating(fields,device:device,generation:UUID(),in:self)) != nil
            if account.method == "oauth", let provider, (try? provider.requireCurrent(for:account,in:self)) != nil,
               (try? account.validateAuthorization(in:self)) != nil,
               let secret = try? vault.read(account), provider.accepts(secret,for:account) {
                status = AccountHost.status(secret)
            } else if canRotate {
                status = AccountHost.status(try? vault.read(account))
            } else { status = "unavailable" }
        } else {
            canRotate = (try? HostAccount.custodian(in:self)) != nil && (try? checkHTTPAccount(row)) != nil
            status = canRotate && (try? vault.httpKey(for:id,in:self)) != nil ? "connected" : "unavailable"
        }
        return .object(["status":.string(status),"canRotate":.bool(canRotate)])
    }

    func checkHTTPAccount(_ row: CJ) throws {
        guard trustsCredential(row) else { throw ComponentAdapterError.denied }
        if let owner = row["owner"] {
            guard row["workspace"]?.uuid == workspaceID, owner.uuid == (try HostAccount.custodian(in:self))
            else { throw ComponentAdapterError.denied }
        }
        let key = try row.identifier("installation"), entry = try row.field("entry"), origin = try row.field("origin")
        guard !HostAccount.reservedService(entry:entry,declaration:"",origin:origin),
              !ComponentOAuthService.required(entry:entry,declaration:"",origin:origin),
              !OAuthProvider.requiresStandard(entry:entry,declaration:"",origin:origin,in:self),
              let package = installed?[key.uuidString],
              let connector = package.manifest.connectors?.first(where:{ $0.id == entry }),
              let body = package.definitions?[connector.entry], !HostAccount.referencesStandard(body),
              body["operations"]?.list.contains(where: {
                  guard let declaration = $0["connection"]?.stringValue,
                        !HostAccount.reservedService(entry:entry,declaration:declaration,origin:origin),
                        !ComponentOAuthService.required(entry:entry,declaration:declaration,origin:origin),
                        !OAuthProvider.requiresStandard(entry:entry,declaration:declaration,origin:origin,in:self)
                  else { return false }
                  return $0["execution"]?["url"]?.text.hasPrefix(origin+"/") == true
              }) == true, let domain = URL(string:origin)?.host, origin == "https://"+domain
        else { throw ComponentAdapterError.denied }
    }

    func checkConnection(_ row: CJ, id: UUID, operation: CJ, definition: CJ) throws {
        if operation["execution"]?["capability"] == .string("account") {
            _ = try connectionEpoch(id)
        } else {
            try requireActiveConnection(id)
        }
        if row["generation"] != nil, row["origin"] == .string(GitHubAppOAuth.origin) {
            let account = try HostAccount.decode(row)
            let route = try GitHubOperation(operation,package:installed?[account.installation.uuidString])
            try account.validateOwner(in:self)
            try account.validateAuthorization(in:self)
            guard account.id == id, !account.expired, GitHubAppOAuth.validSubject(account.subject),
                  GitHubAppOAuth.appID != nil, route.permits(account.scopes),
                  definition["connections"]?.list.first?["origin"] == .string(account.origin)
            else { throw ComponentAdapterError.denied }
            return
        }
        guard let declaration = operation["connection"] else { return }
        let host = operation["execution"]?["adapter"] == .string("host")
        if row["generation"] == nil && !host {
            // Existing legacy HTTP accounts remain removable, but cannot
            // supply a raw API key to an OAuth-only host.
            guard !HostAccount.reservedService(entry:row["entry"]?.text ?? "",declaration:declaration.text,
                                               origin:row["origin"]?.text ?? ""),
                  !ComponentOAuthService.required(entry:row["entry"]?.text ?? "",declaration:declaration.text,
                                                   origin:row["origin"]?.text ?? ""),
                  !OAuthProvider.requiresStandard(entry:row["entry"]?.text ?? "",declaration:declaration.text,
                                                  origin:row["origin"]?.text ?? "",in:self),
                  !HostAccount.referencesStandard(definition)
            else { throw ComponentAdapterError.denied }
            if row["owner"] != nil { try checkHTTPAccount(row) }
            return
        }
        let account = try HostAccount.decode(row)
        try account.validateOwner(in:self)
        try account.validateAuthorization(in:self,operation:operation)
        guard host, account.id == id, declaration == .string(account.declaration),
              !account.expired || operation["execution"]?["capability"] == .string("account"),
              definition["connections"]?.list.first(where:{ $0["id"] == declaration })?["origin"] == .string(account.origin)
        else { throw ComponentAdapterError.denied }
    }

    /// Rotate and disconnect invalidate every dependent lease in the same
    /// commit. Preserve unrelated Areas, user datasets and delivery receipts.
    mutating func retireAccount(_ id: UUID) {
        purgeConnectionContent([id])
        components.connections[id] = nil
        let affected = Set((bindings ?? []).filter {
            $0.kind == .connector && components.settings[$0.id]?["connection"]?.uuid == id
        }.map(\.id))
        cancelComponentReviews(affected)
        for i in (bindings ?? []).indices {
            guard let b = bindings?[i], affected.contains(b.id) else { continue }
            bindings?[i].enabled = false
            bindings?[i].version += 1
            bindings?[i].generation = UUID()
        }
        for (key,row) in components.rules where row["binding"]?.uuid.map(affected.contains) == true {
            components.sync?[key] = nil
            guard var rule = try? automation(row) else { components.rules[key] = nil; continue }
            rule.version += 1
            rule.enabled = false
            rule.current = nil
            rule.pending.removeAll()
            rule.status = .revoked
            rule.clearSync()
            rule.notification = nil
            components.rules[key] = try? .encoding(rule)
        }
    }
}

extension Host {
    func deleteComponentSecrets(_ retired: [UUID:CJ]) throws {
        let vault = HostAccountVault(host:self)
        var failed = false
        for (id,row) in retired {
            do {
                if let generation = row["generation"]?.uuid ?? row["httpGeneration"]?.uuid { try vault.remove(generation) }
                else { try vault.remove(id,legacy:true) }
            } catch { failed = true }
        }
        if failed { throw ComponentAdapterError.unavailable }
    }
}
