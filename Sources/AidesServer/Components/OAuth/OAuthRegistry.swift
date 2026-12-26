import AidesCore
import Foundation

extension ComponentOAuthService {
    /// A declaration or an API origin alone cannot borrow the desktop client's
    /// reviewed registration. Recheck the installer-owned snapshot after upgrades.
    func trusts(_ package: InstalledComponent, installation: UUID) -> Bool {
        switch self {
        case .fastmail, .outlook, .gmail, .gmailagent:
            return GmailOAuth.trusted(package,installation:installation)
        case .onedrive:
            guard package.installation == installation, package.generation != nil,
                  package.manifest.id == "onedrive", let source = package.github, source.official,
                  source.repository == "Aides-Project/comp-onedrive", source.repositoryID == 1507976949,
                  source.version == package.manifest.version,
                  source.digest == package.digest, source.digest == package.source else { return false }
            return true
        case .googledrive, .googledriveagent:
            return GoogleDriveContract.trusted(package,installation:installation)
        case .vercel:
            return VercelOAuth.trusted(package,installation:installation)
        }
    }
}

extension OAuthProvider {
    /// Services with additional protocol or eligibility checks remain host
    /// adapters. A signed standard profile cannot override their identity.
    // Test-scoped registrations must not become process-wide defaults.
    static var installed: [OAuthProvider] { builtins + EcosystemOAuthReview.installed + MCPAuthorization.installed + [
        try? GitHubAppOAuth.profile(),
        try? GmailAgentOAuth.profile(GmailAgentReview.installed),
        try? GoogleDriveOAuth.profile(GoogleDriveOAuth.reviewed),
        VercelService.installed,
        try? GoogleDriveAgentOAuth.profile(GoogleDriveAgentReview.installed)
    ].compactMap { $0 } }

    private static let builtins: [OAuthProvider] = [
        try? CloudflareOAuth.profile(CloudflareOAuth.reviewed), try? FastmailOAuth.profile(),
        try? OneDriveOAuth.profile(OneDriveOAuth.reviewed),
        try? OutlookOAuth.profile(OutlookOAuth.reviewed), GmailOAuth.installed
    ].compactMap { $0 }

    /// Past trusted API origins and declarations remain OAuth-only even
    /// when disabled, withdrawn or unavailable. Check actual destinations too.
    static func requiresStandard(entry: String, declaration: String, origin: String,
                                 endpoint: String? = nil, in state: ServerState) -> Bool {
        let ids = state.oauthReservedIDs
        if ids.contains(entry.lowercased()) || ids.contains(declaration.lowercased()) { return true }
        let origins = state.oauthReservedOrigins
        return [origin,endpoint].compactMap { $0 }.contains { address in
            guard let host = URLComponents(string:address)?.host?.lowercased()
                .trimmingCharacters(in:CharacterSet(charactersIn:".")) else { return false }
            return origins.contains("https://" + host)
        }
    }

    /// Resolve a trusted, installed connector in the caller's workspace.
    /// Neither a package nor a caller may supply an endpoint or a client ID.
    static func standardProfile(installation: UUID, entry: String, in state: ServerState) -> OAuthProvider? {
        guard let workspace = state.workspaceID,
              let installed = state.installed?[installation.uuidString], installed.installation == installation,
              let identity = state.oauthIdentity(entry), identity.profile.isActive,
              identity.profile.entry == entry, identity.profile.matches(installed) else { return nil }
        return try? standardAdapter(identity.profile,epoch:identity.epoch,workspace:workspace,installation:installation)
    }

    func requireCurrent(for account: HostAccount, in state: ServerState) throws {
        try account.validateOwner(in:state)
        if isMastodon {
            do { try GroupMastodonOAuth.requireCurrent(self,account:account,in:state) }
            catch is GroupMastodonOAuth.Failure { throw ComponentAdapterError.denied }
        }
        if let review = ecosystem { try review.requireCurrent(self,account:account,in:state) }
        if let mcp { try mcp.requireCurrent(self,account:account,in:state) }
        if id == "cloudflare" || ComponentOAuthService(rawValue:id) != nil {
            guard account.method == "oauth", account.entry == id, account.declaration == declaration,
                  account.origin == origin else { throw ComponentAdapterError.denied }
            try account.validateAuthorization(in:state)
        }
        if let github {
            guard try GitHubAppOAuth.Client(GitHubAppOAuth.reviewed).digest == github.digest
            else { throw ComponentAdapterError.unavailable }
            try account.validateAuthorization(in:state)
        }
        if standard != nil {
            guard let current = Self.standardProfile(installation:account.installation,entry:account.entry,in:state),
                  sameAuthorization(as:current) else { throw ComponentAdapterError.unavailable }
        } else if Self.requiresStandard(entry:account.entry,declaration:account.declaration,origin:account.origin,in:state) {
            throw ComponentAdapterError.denied
        }
    }
}

extension OAuthCoordinator {
    func profile(for account: HostAccount, in state: ServerState) -> OAuthProvider? {
        guard account.method == "oauth", account.workspace == state.workspaceID else { return nil }
        if account.entry == "mastodon" { return try? GroupMastodonOAuth.profile(account) }
        let builtin = profile(origin:account.origin,declaration:account.declaration)
        guard OAuthProvider.requiresStandard(entry:account.entry,declaration:account.declaration,
                                             origin:account.origin,in:state) else { return builtin }
        guard builtin == nil,
              let resolved = OAuthProvider.standardProfile(installation:account.installation,entry:account.entry,in:state),
              resolved.origin == account.origin, resolved.declaration == account.declaration else { return nil }
        return resolved
    }
}
