import AidesCore
import Foundation

/// An adapter opts in only after both its official installer identity and the
/// provider's public client, callback, scopes and token proof have been reviewed.
/// No unsigned package or login request can populate this registry.
protocol MCPAuthorizationSource: ServiceAdapter {
    static var reviewedMCP: [MCPAuthorization] { get }
}

extension MCPAuthorization {
    static var installed: [OAuthProvider] {
        EcosystemAdapters.all.compactMap { $0 as? any MCPAuthorizationSource.Type }.flatMap { source in
            source.reviewedMCP.compactMap { review -> OAuthProvider? in
                guard review.hasInstallerReview, source.routes.contains(where:{
                    $0.profile == review.id && $0.origin == review.origin && $0.methods == ["oauth"] &&
                    !$0.scopes.isEmpty && $0.scopes.isSubset(of:review.scopes.keys)
                }) else { return nil }
                if review.id == HubSpotReview.id {
                    return try? HubSpotReview.installed?.profile(for:review)
                }
                return try? review.profile()
            }
        }
    }

    func requireCurrent(_ provider: OAuthProvider, account: HostAccount, in state: ServerState) throws {
        guard provider.mcp == self, provider.id == id, provider.origin == origin,
              provider.declaration == id, provider.scopes == Set(scopes.keys),
              matches(account), let installed = state.installed?[account.installation.uuidString],
              trusts(installed,installation:account.installation) else { throw ComponentAdapterError.denied }
        try account.validateAuthorization(in:state)
    }

    private static func reviewed(_ session: ServiceSession, account: HostAccount) async throws -> MCPAuthorization {
        try await session.check()
        let request = session.request
        let state = await request.store.snapshot()
        try state.requirePairedDevice(request.device)
        guard account.method == "oauth", !account.expired, request.capability == "service",
              session.route.methods == ["oauth"], request.profile == session.route.profile,
              session.route.profile == account.entry, session.route.origin == account.origin,
              !session.route.scopes.isEmpty, session.route.scopes.isSubset(of:account.scopes),
              let provider = await OAuthCoordinator.current.profile(for:account,in:state),
              let review = provider.mcp else { throw ComponentAdapterError.denied }
        try provider.requireCurrent(for:account,in:state)
        return review
    }

    /// Use the same vault, single-flight refresh and installation lease as P01.
    /// Check the exact MCP destination *before* allowing even a refresh.
    static func bearer(for url: URL, session: ServiceSession) async throws -> String {
        let account = try session.principal()
        let review = try await reviewed(session,account:account)
        let request = session.request
        let endpoint = try session.endpoint()
        guard let host = request.host, url.absoluteString.utf8.elementsEqual(review.resource.utf8),
              endpoint.privateNetwork == account.privateNetwork,
              try endpoint.validate(review.resource).absoluteString == review.resource
        else { throw ComponentAdapterError.denied }
        let grant = try await OAuthCoordinator.current.credential(account,host:host,store:request.store,check:session.check)
        guard try await reviewed(session,account:account) == review, !grant.expired, grant.refreshPending != true,
              grant.oauth?.verifiedSubject == account.subject,
              try HostAccountVault(host:host).read(account).version == grant.version
        else { throw ComponentAdapterError.denied }
        return grant.access
    }

    static func challenge(_ header: String, session: ServiceSession) async throws {
        let account = try session.principal()
        let review = try await reviewed(session,account:account)
        let permitted = Set(session.route.scopes.compactMap { review.scopes[$0] })
        try review.validateChallenge(header,allowed:permitted)
    }
}
