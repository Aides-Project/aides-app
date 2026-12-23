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
              installed.definition(binding)?["operations"] == .array([operation]),
              let provider = OAuthProvider.standardProfile(installation: account.installation, entry: account.entry, in: state),
              let profile = provider.standard, profile.isActive, profile.matches(installed),
              profile.matches(operation: operation), profile.entry == account.entry,
              profile.declaration == account.declaration, profile.origin == account.origin,
              account.scopes == [profile.read.scope], account.endpoint == nil, !account.privateNetwork
        else { throw ComponentAdapterError.denied }
        return provider
    }

    static func execute(_ request: HostRequest, transport: ServiceTransport) async throws -> CJ {
        let account = try await request.account()
        let state = await request.store.snapshot()
        let provider = try provider(for: account, binding: request.binding, operation: request.operation, in: state)
        guard let profile = provider.standard, profile.profileID == request.profile,
              request.caller == "view", request.input == .object([:]),
              request.selector == profile.id, request.settings["resources"] == .array([.string(profile.id)]),
              request.execution == request.operation["execution"], profile.read.method == "GET",
              profile.read.path.hasPrefix(profile.apiRoot + "/")
        else { throw ComponentAdapterError.denied }

        let route = ServiceRoute(profile: profile.profileID, operation: profile.read.operation, action: "read",
                                 origin: profile.origin, endpoint: .official(profile.origin + profile.read.path),
                                 methods: ["oauth"], scopes: [profile.read.scope], callers: Set(profile.read.callers), inputs: [])
        let session = try await route.authorize(request, transport: transport)
        guard try session.principal() == account else { throw ComponentAdapterError.denied }
        return try await session.readStandardService(provider)
    }
}
