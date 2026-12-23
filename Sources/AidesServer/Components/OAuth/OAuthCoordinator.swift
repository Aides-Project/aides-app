import AidesCore
import Foundation

actor OAuthCoordinator {
    #if DEBUG
    @TaskLocal static var current = OAuthCoordinator()
    #else
    static let current = OAuthCoordinator()
    #endif

    private struct Pending {
        let store: StateStore<ServerState>
        let initiator: UUID
        let account: HostAccount
        let fields: CJ
        let profile: OAuthProvider
        let registration: OAuthRegistration
        let callback: OAuthCallback
    }

    private var pending: [UUID:Pending] = [:]
    private var starting: Set<ObjectIdentifier> = []
    private let providers: [OAuthProvider]
    let transport: ServiceTransport

    init(providers: [OAuthProvider] = OAuthProvider.installed, transport: ServiceTransport = .init()) {
        self.providers = providers
        self.transport = transport
    }

    func profile(origin: String, declaration: String) -> OAuthProvider? {
        let matches = providers.filter { $0.origin == origin && $0.declaration == declaration }
        guard matches.count == 1, let value = matches.first,
              providers.filter({ $0.id == value.id }).count == 1 else { return nil }
        return value
    }

    private func discard(_ id: UUID) {
        pending.removeValue(forKey:id)?.callback.close()
    }

    func invalidate(store: StateStore<ServerState>, device: UUID) {
        for (id,flow) in pending where flow.store === store &&
                (flow.initiator == device || flow.account.owner == device) {
            discard(id)
        }
    }

    func manage(_ p: CJ, gateway: OperationGateway, device: UUID, service: AidesService) async throws -> CJ {
        let state = await service.store.snapshot()
        let principal = try gateway.policy.page(device,in:state)
        guard state.devices?.host == device, p["workspaceID"]?.uuid == principal.workspace,
              state.devices?.profiles.contains(where:{ $0.id == device && $0.verifiedHost == true }) == true else {
            throw ComponentAdapterError.denied
        }
        switch p["action"] {
        case .string("oauthProfiles"):
            try p.fields("action workspaceID","oauthProfiles")
            return .object(["profiles":.array(providers.compactMap { provider in
                guard profile(origin:provider.origin,declaration:provider.declaration) != nil else { return nil }
                return .object(["origin":.string(provider.origin),"declaration":.string(provider.declaration),
                                "scopes":.array(provider.scopes.sorted().map(CJ.string))])
            })])
        case .string("oauthBegin"):
            try p.fields("action revision workspaceID hostCapabilities installation entry name origin declaration method subject scopes","oauthBegin")
            let account = try HostAccount(registration:p,id:UUID(),generation:UUID(),owner:device,state:state,oauth:true)
            let key = ObjectIdentifier(service.store)
            guard let provider = profile(origin:account.origin,declaration:account.declaration),
                  p["revision"]?.intValue == state.contextRevision,
                  let package = state.installed?[account.installation.uuidString] else { throw ComponentAdapterError.denied }
            try gateway.registry.verifyContents(package)
            guard starting.insert(key).inserted else { throw ComponentAdapterError.conflict }
            defer { starting.remove(key) }
            // Starting again supersedes a browser the user has left open.
            for (id,prior) in pending where prior.store === service.store { discard(id) }
            let id = UUID()
            let expiry = ContinuousClock.now + .seconds(300)
            let callback = try await OAuthCallback(provider:provider,expiry:expiry)
            do {
                let (url,registration) = try await provider.begin(account,callback:callback,transport:transport)
                let current = await service.store.snapshot()
                try account.validateOwner(in:current)
                try Task.checkCancellation()
                guard current.contextRevision == state.contextRevision, ContinuousClock.now < expiry else {
                    throw ComponentAdapterError.conflict
                }
                pending[id] = Pending(store:service.store,initiator:device,account:account,fields:p,profile:provider,
                                      registration:registration,callback:callback)
                Task {
                    try? await Task.sleep(until:expiry,clock:.continuous)
                    discard(id)
                }
                return .object(["flow":.id(id),"authorization":.string(url.absoluteString)])
            } catch {
                callback.close()
                throw ComponentAdapterError.unavailable
            }
        case .string("oauthPoll"), .string("oauthCancel"):
            try p.fields("action workspaceID flow","oauthPoll")
            let id = try p.identifier("flow")
            guard let flow = pending[id], flow.store === service.store, flow.initiator == device,
                  flow.account.workspace == principal.workspace else { throw ComponentAdapterError.denied }
            if p["action"] == .string("oauthCancel") { discard(id); return .object([:]) }
            guard flow.fields["revision"]?.intValue == state.contextRevision else {
                discard(id)
                throw ComponentAdapterError.conflict
            }
            guard let result = try flow.callback.consume() else { return .object(["pending":.bool(true)]) }
            defer { discard(id) }
            guard case .code(let code) = result else { return .object(["denied":.bool(true)]) }
            let secret: HostAccountSecret
            do {
                secret = try await flow.profile.exchange(.code(code,flow.callback),account:flow.account,
                                                         registration:flow.registration,transport:transport)
            } catch { throw ComponentAdapterError.unavailable }
            // A valid callback is one-shot, but cancellation or a superseding
            // sign-in can still invalidate the attempt during token exchange.
            guard !Task.isCancelled, pending[id] != nil, ContinuousClock.now < flow.callback.expiry else {
                _ = await flow.profile.withdraw(secret,for:flow.account,transport:transport)
                throw ComponentAdapterError.denied
            }
            discard(id)
            return try await gateway.registerHostAccount(flow.fields,device:device,service:service,oauth:secret)
        default: throw ComponentAdapterError.invalid
        }
    }

    struct Key: Hashable {
        let store: ObjectIdentifier
        let generation: UUID
    }

    enum Rotation {
        case success(HostAccountSecret)
        case withdrawn(String)
        case failed
    }
    var refreshing: [Key:Task<Rotation,Never>] = [:]
}
