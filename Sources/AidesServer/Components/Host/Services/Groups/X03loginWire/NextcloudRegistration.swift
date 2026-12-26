import AidesCore
import Foundation

/// Frozen before opening a browser. In particular, repairing a device under
/// the same UUID invalidates its browser receipt, even if the owner survives.
struct NextcloudManagementScope: Sendable {
    let device: UUID
    let workspace: UUID
    let owner: UUID
    let revision: Int
    let installation: UUID
    let generation: UUID
    let source: ComponentServiceSource
    private let pairings: [String:UUID]

    init(_ p: CJ, device: UUID, state: ServerState) throws {
        let scope = try Policy().page(device, in: state)
        let owner = try HostAccount.custodian(in: state)
        let id = try p.identifier("installation")
        guard let revision = p["revision"]?.intValue, revision == state.contextRevision,
              p["workspaceID"]?.uuid == scope.workspace,
              let source = ComponentServiceSource.source(try p.field("entry")), source.requiresNextcloudLogin,
              let package = state.installed?[id.uuidString], package.installation == id,
              package.manifest.id == source.component, let generation = package.generation
        else { throw ComponentAdapterError.denied }
        try package.requireClient(p)
        self.workspace = scope.workspace
        self.device = device
        self.owner = owner
        self.revision = revision
        self.source = source
        installation = id
        self.generation = generation
        pairings = state.tokenOwners.filter { $0.value == device || $0.value == owner }
    }

    func check(_ state: ServerState) throws {
        guard try Policy().page(device, in: state).workspace == workspace,
              try HostAccount.custodian(in: state) == owner, state.contextRevision == revision,
              pairings == state.tokenOwners.filter({ $0.value == device || $0.value == owner }),
              let package = state.installed?[installation.uuidString], package.installation == installation,
              package.manifest.id == source.component, package.generation == generation
        else { throw ComponentAdapterError.conflict }
    }

    func verify(_ state: ServerState, registry: ComponentRegistry) throws {
        try check(state)
        guard let package = state.installed?[installation.uuidString] else { throw ComponentAdapterError.conflict }
        try registry.verifyContents(package)
    }
}

/// Internal Login Flow v2 publication. No management payload is ever decoded
/// into a credential. The client can only select a reviewed route and scopes.
struct NextcloudRegistration: Sendable {
    let scope: NextcloudManagementScope
    let endpoint: String
    let privateNetwork: Bool
    let deadline = ContinuousClock.now + .seconds(1200)
    private let fields: [String:CJ]
    private let proposed: HostAccount
    private let identity: WorkspaceAccountIdentity?
    private let reconnect: WorkspaceConnection?

    init(_ p: CJ, device: UUID, state: ServerState, registry: ComponentRegistry) throws {
        try p.fields("action workspaceID revision hostCapabilities installation entry endpoint privateNetwork name scopes confirmed identity reauthorizeConnection", "nextcloudBegin")
        guard p["action"] == .string("nextcloudBegin"), p["confirmed"] == .bool(true),
              let privateNetwork = p["privateNetwork"]?.boolValue,
              p["identity"] == nil || p["reauthorizeConnection"] == nil
        else { throw ComponentAdapterError.denied }
        let scope = try NextcloudManagementScope(p, device: device, state: state)
        try scope.verify(state, registry: registry)
        let endpoint = try p.field("endpoint")
        _ = try ServiceInstance(bound: endpoint, privateNetwork: privateNetwork)
        let source = scope.source
        let id = try p["reauthorizeConnection"].map { _ in try p.identifier("reauthorizeConnection") }
        let link = id.flatMap { state.accounts.links[$0] }
        let group = try p["identity"].map { _ in try p.identifier("identity") } ?? link?.account
        if let group {
            guard let selected = state.accounts.identities[group], selected.id == group, !selected.paused,
                  selected.provider == "Nextcloud", selected.proof == nil else { throw ComponentAdapterError.denied }
            identity = selected
        } else { identity = nil }
        guard id == nil || link != nil else { throw ComponentAdapterError.denied }
        reconnect = link
        self.scope = scope
        self.endpoint = endpoint
        self.privateNetwork = privateNetwork
        var values: [String:CJ] = ["installation":.id(scope.installation), "entry":.string(source.id),
            "origin":.string(source.origin), "declaration":.string(source.id), "method":.string(source.method),
            "name":.string(try p.field("name")), "endpoint":.string(endpoint), "privateNetwork":.bool(privateNetwork),
            "scopes":p["scopes"] ?? .null, "subject":.string("pending")]
        values["hostCapabilities"] = p["hostCapabilities"]
        fields = values
        // The provisional row is never persisted. Run the full host contract
        // before even issuing an anonymous request to the supplied instance.
        proposed = try HostAccount(registration:.object(values), id:id ?? UUID(), generation:UUID(),
            owner:scope.owner, state:state, authorizedBy:device)
        try check(state)
    }

    func check(_ state: ServerState, uid: String? = nil) throws {
        try scope.check(state)
        guard ContinuousClock.now < deadline, state.components.connections[proposed.id] == nil
        else { throw ComponentAdapterError.conflict }
        if let identity {
            guard state.accounts.identities[identity.id] == identity else { throw ComponentAdapterError.conflict }
            let links = state.accounts.links.filter { $0.value.account == identity.id }
            guard !links.isEmpty else { throw ComponentAdapterError.conflict }
            for (id, link) in links {
                guard let row = state.components.connections[id] ?? link.recovery?["row"] else {
                    throw ComponentAdapterError.conflict
                }
                let prior = try HostAccount.decode(row)
                guard prior.id == id, prior.isNextcloud, prior.endpoint == endpoint,
                      prior.privateNetwork == privateNetwork,
                      uid.map({ prior.subject.utf8.elementsEqual($0.utf8) }) ?? true
                else { throw ComponentAdapterError.denied }
                try prior.validateOwner(in: state)
            }
        }
        if let link = reconnect {
            guard state.accounts.links[proposed.id] == link, !link.paused, link.cleanup == nil,
                  [.disconnected,.reauthorizationRequired].contains(link.status),
                  link.recovery?["installationGeneration"]?.uuid == scope.generation,
                  let row = link.recovery?["row"] else { throw ComponentAdapterError.conflict }
            let prior = try HostAccount.decode(row)
            guard prior.installation == proposed.installation, prior.entry == proposed.entry,
                  proposed.scopes.isSubset(of: prior.scopes) else { throw ComponentAdapterError.denied }
        }
    }

    func commit(_ credential: NextcloudCredential, service: AidesService, registry: ComponentRegistry) async throws -> UUID {
        let vault = HostAccountVault(host: service.host)
        let generation = UUID()
        do {
            try await service.store.update { state in
                try check(state, uid: credential.uid)
                try scope.verify(state, registry: registry)
                var values = fields
                values["subject"] = .string(credential.uid)
                let row = try HostAccount(registration:.object(values), id:proposed.id, generation:generation,
                    owner:scope.owner, state:state, authorizedBy:scope.device)
                try credential.requireDedicated(in: state, vault: vault, account: row)
                try state.editContext(scope.revision, device:scope.device)
                let group = identity ?? WorkspaceAccountIdentity(id:UUID(), provider:"Nextcloud", name:row.name)
                state.accounts.identities[group.id] = group
                // Reconnection never re-enables a binding or restores an old
                // resource implicitly. The user must select the resource again.
                state.accounts.links[row.id] = WorkspaceConnection(account:group.id)
                state.components.connections[row.id] = try .encoding(row)
                try Task.checkCancellation()
                try vault.stage(HostAccountSecret(access:credential.secret), for:row)
            }
        } catch {
            try? vault.remove(generation)
            throw error
        }
        return proposed.id
    }
}

extension HostAccount {
    var isNextcloud: Bool {
        guard let source = ComponentServiceSource.source(entry), source.requiresNextcloudLogin else { return false }
        return declaration == entry && origin == source.origin && method == source.method && endpoint != nil
    }
}

extension NextcloudCredential {
    /// An app password is a per-connection revocation unit. Do not let an
    /// instance reuse a sibling's secret across products or account labels.
    func requireDedicated(in state: ServerState, vault: HostAccountVault, account: HostAccount) throws {
        let site = try ServiceInstance(endpoint: ServiceEndpoint.selfHosted(account))
        for row in state.components.connections.values where row["method"] == .string("appPassword") {
            let sibling = try HostAccount.decode(row)
            // Use the same origin and deployment comparison as the browser
            // receipt, including a trailing slash and the default HTTPS port.
            guard sibling.isNextcloud, let address = sibling.endpoint,
                  sibling.subject.utf8.elementsEqual(uid.utf8),
                  (try? site.requireBase(address)) != nil else { continue }
            let current = try Self.decode(vault.read(sibling).access, subject:sibling.subject)
            guard current.password != password else { throw ComponentAdapterError.denied }
        }
    }
}
