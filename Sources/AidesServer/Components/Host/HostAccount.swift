import AidesCore
import Foundation

/// The principal is independent of the label, the initiating device and the
/// Area. A connector may be bound in several Areas, each with narrower grants.
struct HostAccount: Codable, Equatable, Sendable {
    let id: UUID
    let generation: UUID
    let workspace: UUID
    let owner: UUID
    // Audit metadata only. Revoking this pairing does not revoke the host's grant.
    let authorizedBy: UUID?
    let installation: UUID
    let entry: String
    let declaration: String
    let origin: String
    let name: String
    let subject: String
    let method: String
    let endpoint: String?
    let privateNetwork: Bool
    let expiresAt: Int?
    var expired: Bool { expiresAt.map { Double($0) <= Date.now.timeIntervalSince1970 } ?? false }
    private let permissions: [String]
    var scopes: Set<String> { Set(permissions) }

    static func decode(_ row: CJ) throws -> Self {
        do { return try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(row)) }
        catch { throw ComponentAdapterError.denied }
    }

    var projection: CJ {
        .object(["id":.id(id), "installation":.id(installation), "entry":.string(entry),
                 "origin":.string(origin), "name":.string(name), "method":.string(method),
                 "declaration":.string(declaration), "scopes":.array(permissions.map(CJ.string))])
    }

    static func validate(_ text: String, limit: Int) throws {
        guard !text.isEmpty, text.utf8.count <= limit,
              text.trimmingCharacters(in:.whitespacesAndNewlines) == text,
              text.rangeOfCharacter(from:.controlCharacters) == nil, !text.contains(where: \.isNewline)
        else { throw ComponentAdapterError.invalid }
    }

    private static func scopes(_ p: CJ) throws -> [String] {
        let values = try p.packageArray("scopes","account")
        guard (1...128).contains(values.count), Set(values).count == values.count,
              values.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 256 &&
                  $0.utf8.allSatisfy { (33...126).contains($0) && ![34,44,92].contains($0) } })
        else { throw ComponentAdapterError.invalid }
        return values.sorted()
    }

    /// Only a shape check. H6 must independently validate the service profile,
    /// endpoint, root, DNS answers and actual peer before any authentication.
    private static func validateAddress(_ text: String, origin: Bool) throws {
        try validate(text,limit:2048)
        guard !text.contains("\\"), let parts = URLComponents(string:text), let host = parts.host,
              !host.isEmpty, let scheme = parts.scheme, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, (1...65535).contains(parts.port ?? 443),
              parts.url?.absoluteString == text,
              ["https","imaps","smtps","smtp+starttls"].contains(scheme),
              scheme == "https" || (parts.path.isEmpty && parts.port != nil),
              !origin || (scheme == "https" && parts.path.isEmpty && parts.port == nil && text == "https://" + host)
        else { throw ComponentAdapterError.invalid }
    }

    init(registration p: CJ, id: UUID, generation: UUID, owner: UUID,
         state: ServerState, oauth: Bool = false, authorizedBy: UUID? = nil) throws {
        guard let workspace = state.workspaceID else { throw ComponentAdapterError.denied }
        self.workspace = workspace
        self.id = id
        self.generation = generation
        self.owner = owner
        if let authorizedBy { try state.requirePairedDevice(authorizedBy) }
        self.authorizedBy = authorizedBy
        self.installation = try p.identifier("installation")
        entry = try p.field("entry")
        declaration = try p.field("declaration")
        origin = try p.field("origin")
        name = try p.field("name")
        subject = try p.field("subject")
        method = try p.field("method")
        permissions = try Self.scopes(p)
        // OAuth access-token expiry belongs to the refreshable secret. A
        // manually supplied expiry instead bounds the entire grant.
        expiresAt = oauth ? nil : p["expiresAt"]?.intValue
        endpoint = try p["endpoint"].map { _ in try p.field("endpoint") }
        privateNetwork = p["privateNetwork"] == .bool(true)
        try Self.validate(name,limit:160)
        try Self.validate(subject,limit:512)
        try Self.validateAddress(origin,origin:true)
        if let endpoint { try Self.validateAddress(endpoint,origin:false) }
        // Also applies on rotation. The verified browser callback is the
        // only registration path, even when no provider is currently installed.
        if ComponentOAuthService.required(entry:entry,declaration:declaration,origin:origin,endpoint:endpoint) {
            guard oauth, declaration != "vercel" || VercelService.installed != nil,
                  ComponentOAuthService.matches(entry:entry,declaration:declaration,origin:origin)
            else { throw ComponentAdapterError.denied }
        }
        guard oauth ? method == "oauth" : ["token","appPassword"].contains(method),
              p["privateNetwork"] == nil || p["privateNetwork"]?.boolValue != nil,
              !privateNetwork || endpoint != nil,
              let package = state.installed?[installation.uuidString],
              let connector = package.manifest.connectors?.first(where:{ $0.id == entry }),
              let body = package.definitions?[connector.entry],
              body["connections"]?.list.filter({ $0["id"] == .string(declaration) }).map({ $0["origin"] }) == [.string(origin)],
              (oauth && origin == GitHubAppOAuth.origin) || body["operations"]?.list.contains(where: {
                  $0["execution"]?["adapter"] == .string("host") && $0["connection"] == .string(declaration)
              }) == true
        else { throw ComponentAdapterError.denied }
        // Bind only the intended protocol at registration and rotation.
        // Repeat this check on dispatch for pre-existing registrations.
        switch declaration {
        case "notion": try NotionService.validateAccount(self)
        case "webdav": _ = try WebDAVService.endpoint(self)
        case "onedrive": _ = try OneDriveOAuth.requested(scopes)
        case "imap", "icloud": _ = try IMAPClient.endpoint(self)
        case "smtp", "icloudsmtp": _ = try SMTPClient.endpoint(self)
        default: break
        }
        try package.requireClient(p)
        try validateOwner(in:state)
        try validateAuthorization(in:state)
    }

    /// A standard service remains OAuth-only even before first sync and
    /// after expiry or withdrawal. Recheck old rows as well as new grants.
    func validateAuthorization(in state: ServerState, operation: CJ? = nil) throws {
        guard let package = state.installed?[installation.uuidString],
              let connector = package.manifest.connectors?.first(where:{ $0.id == entry }),
              let body = package.definitions?[connector.entry] else { throw ComponentAdapterError.denied }
        let reserved = ComponentOAuthService.required(entry:entry,declaration:declaration,origin:origin,endpoint:endpoint)
        // Old non-OAuth rows remain inspectable for removal. They cannot
        // register, rotate or authorize an OAuth-only ServiceRoute.
        if reserved {
            guard method == "oauth",
                  ComponentOAuthService.matches(entry:entry,declaration:declaration,origin:origin)
            else { throw ComponentAdapterError.denied }
            // Only a reviewed Assist instance can have an endpoint. Its
            // resource, private-network consent and installer must still
            // match current host pins, including after an account restore.
            if ComponentOAuthService.mcpOrigins[entry] != nil {
                guard let mcp = OAuthCoordinator.current.profile(origin:origin,declaration:entry)?.mcp,
                      mcp.matches(self), mcp.trusts(package,installation:installation)
                else { throw ComponentAdapterError.denied }
            } else if entry == "mastodon" {
                try GroupMastodonOAuth.validate(self)
                guard GroupMastodonOAuth.trusts(package,installation:installation) else { throw ComponentAdapterError.denied }
            } else if entry == "shopify" {
                guard !privateNetwork, let endpoint,
                      OAuthCoordinator.current.profile(origin:origin,declaration:entry)?.ecosystem?.endpoint == endpoint
                else { throw ComponentAdapterError.denied }
            } else if endpoint != nil || privateNetwork { throw ComponentAdapterError.denied }
        }
        let shared = Self.sharedOAuthOrigin(entry:entry,declaration:declaration,origin:origin)
        if let service = ComponentOAuthService(rawValue:entry) {
            guard service.trusts(package,installation:installation),
                  body["connections"]?.list.filter({ $0["id"] == .string(declaration) }).map({ $0["origin"] }) == [.string(origin)],
                  body["operations"]?.list.contains(where:{
                      $0["execution"]?["adapter"] == .string("host") && $0["connection"] == .string(declaration)
                  }) == true else { throw ComponentAdapterError.denied }
        }
        if origin == GitHubAppOAuth.origin {
            try GitHubAppOAuth.validate(self,package:package)
        }
        try GmailOAuth.validateInstallation(self,package:package)
        if declaration == "cloudflare" || origin == CloudflareService.origin {
            try CloudflareOAuth.validateAccount(self, in:state)
        }
        if let purpose = GoogleDrivePurpose(rawValue:entry) {
            guard GoogleDriveContract.trusted(package,installation:installation),
                  method == "oauth", endpoint == nil, !privateNetwork, declaration == entry,
                  origin == purpose.origin, purpose.permits(scopes) else { throw ComponentAdapterError.denied }
        } else if (GoogleDriveContract.reserves(origin) && !shared) || GoogleDriveContract.reserves(endpoint) {
            throw ComponentAdapterError.denied
        }
        if entry == "vercel", method == "oauth" {
            guard VercelOAuth.trusted(package,installation:installation),
                  declaration == entry, origin == VercelService.origin, endpoint == nil, !privateNetwork,
                  let provider = VercelService.installed, scopes.isSubset(of:provider.scopes),
                  VercelOAuth.permits(scopes), subject == "oauth" || VercelOAuth.validUser(subject)
            else { throw ComponentAdapterError.denied }
        }
        try validateService(in:package,body:body,operation:operation)
        if OAuthServiceProfile.requiresNative(entry) || Self.referencesStandard(body) ||
           OAuthProvider.requiresStandard(entry:entry,declaration:declaration,origin:origin,endpoint:endpoint,in:state) {
            guard method == "oauth", endpoint == nil, !privateNetwork,
                  let profile = OAuthProvider.standardProfile(installation:installation,entry:entry,in:state)?.standard,
                  profile.declaration == declaration, profile.origin == origin,
                  profile.permits(scopes)
            else { throw ComponentAdapterError.denied }
            if let operation {
                guard profile.permits(scopes,for:operation) else { throw ComponentAdapterError.denied }
            }
        }
    }

    static func referencesStandard(_ definition: CJ) -> Bool {
        definition["operations"]?.list.contains {
            guard let id = $0["execution"]?["profile"]?["id"]?.stringValue else { return false }
            return id.hasPrefix("oauth.") || OAuthServiceProfile.requiresNative(id)
        } == true
    }

    static func custodian(in state: ServerState) throws -> UUID {
        if let pin = state.accounts.custody {
            guard pin.available, pin.workspace == state.workspaceID else { throw ComponentAdapterError.denied }
            if let owner = pin.principal, pin.independent { return owner }
            // No desktop registration is necessary to create the first
            // server-owned connection. Never infer an old owner's identity.
            if pin.principal == nil, state.devices?.host == nil {
                guard pin.allowsFirstRegistration,
                      state.components.connections.values.allSatisfy({ row in
                          row["owner"]?.uuid == pin.workspace || ServerCustody.isLegacyKey(row)
                      }), state.accounts.links.values.allSatisfy({ $0.recovery == nil })
                else { throw ComponentAdapterError.denied }
                return pin.workspace
            }
        }
        guard let owner = state.accounts.custody?.principal ?? state.devices?.host,
              state.devices?.profiles.contains(where:{ $0.id == owner && $0.verifiedHost == true }) == true
        else { throw ComponentAdapterError.denied }
        try state.requirePairedDevice(owner)
        return owner
    }

    func validateOwner(in state: ServerState) throws {
        guard workspace == state.workspaceID, owner == (try Self.custodian(in:state))
        else { throw ComponentAdapterError.denied }
    }

    func rotating(_ p: CJ, device: UUID, generation: UUID, in state: ServerState) throws -> Self {
        try validateOwner(in:state)
        guard method != "oauth", Set(try Self.scopes(p)).isSubset(of:scopes)
        else { throw ComponentAdapterError.denied }
        var fields = try CJ.encoding(self).objectValue ?? [:]
        fields["hostCapabilities"] = p["hostCapabilities"]
        fields["scopes"] = p["scopes"]
        fields["expiresAt"] = p["expiresAt"]
        return try Self(registration:.object(fields),id:id,generation:generation,owner:owner,state:state,authorizedBy:device)
    }
}

struct HostAccountSecret: Codable, Sendable {
    let access: String
    let refresh: String?
    let expiresAt: Int?
    private(set) var version: UUID
    private(set) var refreshPending: Bool?

    func claimingRefresh() -> Self {
        var copy = self
        copy.version = UUID()
        copy.refreshPending = true
        return copy
    }

    let oauth: OAuthRegistration?

    var refreshExpired: Bool {
        oauth?.refreshExpiresAt.map { Double($0) <= Date.now.timeIntervalSince1970 } ?? false
    }

    init(access: String, refresh: String? = nil, expiresAt: Int? = nil, oauth: OAuthRegistration? = nil) throws {
        try HostAccount.validate(access,limit:32768)
        if let refresh { try HostAccount.validate(refresh,limit:32768) }
        if let expiresAt {
            guard Double(expiresAt) > Date.now.timeIntervalSince1970, expiresAt < 253_402_300_800
            else { throw ComponentAdapterError.invalid }
        }
        self.access = access
        self.refresh = refresh
        self.expiresAt = expiresAt
        self.oauth = oauth
        version = UUID()
    }

    var expired: Bool { expiresAt.map { Double($0) <= Date.now.timeIntervalSince1970 } ?? false }
}
