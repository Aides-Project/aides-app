import AidesCore
import Foundation

/// A service reference selects one signed request, never a transport template.
/// The same resolver pins the grant and authorizes live dispatch.
enum OAuthServiceRead {
    static func provider(for account: HostAccount, binding: ComponentBinding, operation: CJ,
                         in state: ServerState) throws -> OAuthProvider {
        guard account.method == "oauth", account.workspace == state.workspaceID,
              account.installation.uuidString == binding.component, account.entry == binding.entry,
              let installed = state.installed?[binding.component], installed.installation == account.installation,
              installed.definition(binding)?["operations"]?.list.contains(operation) == true,
              let provider = OAuthProvider.standardProfile(installation: account.installation, entry: account.entry, in: state),
              let profile = provider.standard, profile.isActive, profile.matches(installed),
              profile.permits(account.scopes,for:operation), profile.entry == account.entry,
              profile.declaration == account.declaration, profile.origin == account.origin,
              !account.expired, account.endpoint == nil, !account.privateNetwork
        else { throw ComponentAdapterError.denied }
        return provider
    }

    static func execute(_ request: HostRequest, transport: ServiceTransport) async throws -> CJ {
        let account = try await request.account()
        let state = await request.store.snapshot()
        let provider = try provider(for: account, binding: request.binding, operation: request.operation, in: state)
        guard let profile = provider.standard, profile.profileID == request.profile,
              !profile.native, request.selector == profile.id, request.settings["resources"] == .array([.string(profile.id)]),
              request.execution == request.operation["execution"] else { throw ComponentAdapterError.denied }
        if !profile.actions.isEmpty {
            return try await invoke(request,account:account,profile:profile,provider:provider,transport:transport)
        }
        guard request.caller == "view", request.input == .object([:]), profile.read.method == "GET",
              profile.read.path.hasPrefix(profile.apiRoot + "/")
        else { throw ComponentAdapterError.denied }

        let route = ServiceRoute(profile: profile.profileID, operation: profile.read.operation, action: "read",
                                 origin: profile.origin, endpoint: .official(profile.origin + profile.read.path),
                                 methods: ["oauth"], scopes: [profile.read.scope], callers: Set(profile.read.callers), inputs: [])
        let session = try await route.authorize(request, transport: transport)
        guard try session.principal() == account else { throw ComponentAdapterError.denied }
        return try await session.readStandardService(provider)
    }

    private static func invoke(_ request: HostRequest, account: HostAccount, profile: OAuthServiceProfile,
                               provider: OAuthProvider, transport: ServiceTransport) async throws -> CJ {
        guard let host = request.host, let action = profile.action(for:request.operation), let http = action.http,
              let purpose = DataPurpose.destination(caller:request.caller,local:request.localModel),
              action.uses.contains(purpose.rawValue), let grant = request.purposeGrant
        else { throw ComponentAdapterError.denied }
        let prepared = try OAuthTableRequest(profile:profile,operation:request.operation,input:request.input)
        let route = ServiceRoute(profile:profile.profileID,operation:action.operation,action:action.action,
            origin:profile.origin,endpoint:.official(profile.origin + profile.apiRoot),
            methods:["oauth"],scopes:action.scopes,callers:action.callers,inputs:Set(http.parameters.keys),
            uses:Set(action.uses.compactMap(DataPurpose.init(rawValue:))))
        let session = try await route.authorize(request,transport:transport)
        guard try session.principal() == account else { throw ComponentAdapterError.denied }
        let access = try await request.accountSecret(account,requiring:action.scopes)
        let vault = HostAccountVault(host:host)
        let secret = try vault.read(account)
        guard secret.access == access, !secret.expired, secret.refreshPending != true,
              provider.accepts(secret,for:account) else { throw ComponentAdapterError.denied }

        return try await prepared.perform(transport:transport,secret:secret) {
            try await session.check()
            let current = await request.store.snapshot()
            try current.requirePairedDevice(request.device)
            let active = try Self.provider(for:account,binding:request.binding,operation:request.operation,in:current)
            guard active.sameAuthorization(as:provider),
                  let live = try DataPurposePolicy.grant(for:request.operation,binding:request.binding,state:current),
                  grant.permits(purpose,current:live.sources), live.allowed.contains(purpose), live.expiresAt > .now,
                  !secret.expired, try vault.read(account).version == secret.version
            else { throw ComponentAdapterError.denied }
        }
    }
}
