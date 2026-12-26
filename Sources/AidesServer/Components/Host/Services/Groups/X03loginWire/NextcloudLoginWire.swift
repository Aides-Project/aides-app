import AidesCore
import Foundation

/// The browser challenge lives only in this process. The device receives the
/// browser URL once, then polls using an unrelated, device-bound local handle.
actor NextcloudLoginWire {
    static let shared = NextcloudLoginWire()

    private struct Flow {
        let registration: NextcloudRegistration
        let store: StateStore<ServerState>
        let login: NextcloudLogin
        let expiry: Task<Void, Never>
        var request: Task<UUID?, any Error>?
    }
    private var active: [UUID:Flow] = [:]
    private var starting = 0

    func manage(_ p: CJ, gateway: OperationGateway, device: UUID, service: AidesService) async throws -> CJ {
        guard gateway.registry.workspace == service.host.directory else { throw ComponentAdapterError.denied }
        let state = await service.store.snapshot()
        let principal = try gateway.policy.page(device, in: state)
        guard p["workspaceID"]?.uuid == principal.workspace else { throw ComponentAdapterError.denied }
        switch p["action"] {
        case .string("nextcloudBegin"):
            let grant = try NextcloudRegistration(p, device:device, state:state, registry:gateway.registry)
            let store = service.store
            guard starting + active.count < 64,
                  active.values.filter({ $0.store === store && $0.registration.scope.device == device }).count < 8
            else { throw ComponentAdapterError.unavailable }
            starting += 1
            defer { starting -= 1 }
            let login = try NextcloudLogin(bound:grant.endpoint, privateNetwork:grant.privateNetwork,
                                          transport:OAuthCoordinator.current.transport) {
                try grant.check(await store.snapshot())
            }
            let browser = try await login.begin()
            try grant.check(await store.snapshot())
            let id = UUID()
            let expiry = Task {
                do { try await Task.sleep(until: grant.deadline, clock: .continuous) } catch { return }
                await end(id)
            }
            active[id] = Flow(registration:grant, store:store, login:login, expiry:expiry)
            return .object(["flow":.id(id), "login":.string(browser.absoluteString)])

        case .string("nextcloudPoll"), .string("nextcloudCancel"):
            try p.fields("action workspaceID revision hostCapabilities flow", "nextcloudPoll")
            let id = try p.identifier("flow")
            guard let flow = active[id], flow.store === service.store,
                  flow.registration.scope.device == device, flow.registration.scope.workspace == principal.workspace
            else { throw ComponentAdapterError.denied }
            if p["action"] == .string("nextcloudCancel") {
                await end(id)
                return .object([:])
            }
            guard flow.request == nil, p["revision"]?.intValue == flow.registration.scope.revision
            else { throw ComponentAdapterError.conflict }
            do {
                try flow.registration.check(state)
                let request = Task<UUID?, any Error> {
                    guard let credential = try await flow.login.poll() else { return nil }
                    try Task.checkCancellation()
                    return try await flow.registration.commit(credential, service:service, registry:gateway.registry)
                }
                active[id]?.request = request
                let connection = try await withTaskCancellationHandler {
                    try await request.value
                } onCancel: { request.cancel() }
                guard active[id] != nil else { throw ComponentAdapterError.denied }
                if let connection {
                    await end(id)
                    let current = await service.store.snapshot()
                    guard try gateway.policy.page(device, in:current) == principal,
                          current.components.connections[connection]?["entry"] == .string(flow.registration.scope.source.id)
                    else { throw ComponentAdapterError.denied }
                    return .object(["status":.string("connected"), "connection":.id(connection)])
                }
                active[id]?.request = nil
                return .object(["status":.string("waiting")])
            } catch {
                await end(id)
                throw error
            }

        case .string("nextcloudChoices"):
            return try await gateway.nextcloudChoices(p, device:device, service:service, state:state)
        default: throw ComponentAdapterError.invalid
        }
    }

    private func end(_ id: UUID) async {
        guard let flow = active.removeValue(forKey:id) else { return }
        flow.request?.cancel()
        flow.expiry.cancel()
        await flow.login.cancel()
    }

    func cancelStale(in store: StateStore<ServerState>) async {
        let state = await store.snapshot()
        let ids = active.compactMap { key, flow in
            flow.store === store && (try? flow.registration.check(state)) == nil ? key : nil
        }
        for id in ids { await end(id) }
    }
}

extension OperationGateway {
    fileprivate func nextcloudChoices(_ p: CJ, device: UUID, service: AidesService, state: ServerState) async throws -> CJ {
        try p.fields("action workspaceID revision hostCapabilities installation entry connection parent", "nextcloudChoices")
        let scope = try NextcloudManagementScope(p, device:device, state:state)
        try scope.verify(state, registry:registry)
        let id = try p.identifier("connection")
        guard let row = state.components.connections[id],
              p["parent"] == nil || scope.source.id == "nextcloud" else { throw ComponentAdapterError.denied }
        let account = try HostAccount.decode(row)
        guard account.id == id, account.entry == scope.source.id, account.isNextcloud,
              account.installation == scope.installation, !account.expired, let endpoint = account.endpoint
        else { throw ComponentAdapterError.denied }
        try account.validateOwner(in:state)
        try account.validateAuthorization(in:state)
        try state.requireActiveConnection(id)
        let store = service.store
        let vault = HostAccountVault(host:service.host)
        let epoch = try state.connectionEpoch(id)
        let secret = try vault.read(account)
        guard !secret.expired, secret.refresh == nil, secret.oauth == nil else { throw ComponentAdapterError.denied }
        let login = try NextcloudCredential.decode(secret.access, subject:account.subject)
        let check: @Sendable () async throws -> Void = {
            let current = await store.snapshot()
            try scope.check(current)
            try current.requireActiveConnection(id)
            guard current.components.connections[id] == row, try current.connectionEpoch(id) == epoch,
                  try vault.read(account).version == secret.version else { throw ComponentAdapterError.conflict }
        }
        return try await AccountConnectionWork.shared.run(in:store, connection:id) {
            let site = try ServiceInstance(bound:endpoint, privateNetwork:account.privateNetwork)
            let transport = OAuthCoordinator.current.transport
            let items: [CJ]
            if scope.source.id == "nextcloud" {
                guard account.scopes.contains("dav.list") else { throw ComponentAdapterError.denied }
                let parent = try p["parent"].map { _ in try p.field("parent") } ?? "/"
                let folders = try await login.folders(in:site, parent:parent, transport:transport, check:check)
                items = folders.map {
                    .object(["id":.string($0), "name":.string($0), "writable":.bool(false)])
                }
            } else {
                let dav = try DAVScope(profile:scope.source.id, uid:account.subject)
                let cards = dav.profile == "carddav"
                guard account.scopes.contains(cards ? "card.read" : "cal.read") else {
                    throw ComponentAdapterError.denied
                }
                let rows = try await login.collections(in:site, profile:scope.source.id, transport:transport, check:check)
                items = try rows.map { row in
                    try row.requireReadable()
                    let label = row.properties["displayname"].flatMap {
                        (try? HostAccount.validate($0, limit:512)) != nil ? $0 : nil
                    } ?? row.name
                    try HostAccount.validate(row.name, limit:512)
                    // A server may advertise write privileges on a system
                    // address book. Reuse the mutation policy without any I/O.
                    let permitted = !cards || (try? dav.checkWritable(row.path + ["probe.vcf"])) != nil
                    return .object(["id":.string(row.name), "name":.string(label),
                                    "writable":.bool(permitted && (row.canCreate || row.canUpdate))])
                }
            }
            try await check()
            return .object(["items":.array(items)])
        }
    }
}
