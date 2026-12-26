import AidesCore
import Foundation

extension OAuthProvider {
    var isMastodon: Bool { id == "mastodon" }
}

/// There is no publisher-wide client. The only variable authority is a
/// user-selected public instance, never a URL supplied by a component.
enum GroupMastodonOAuth {
    enum Failure: String, Error {
        case instance, version, metadata, scopes, registration, rateLimited
    }

    /// Only in the pending flow and the host vault. Never project this to
    /// a paired device or store it in the public account record.
    struct Credential: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let secret: String
        let callbackDigest: String
        var description: String { "<private registration>" }
        var debugDescription: String { description }
    }

    static let origin = "https://mastodon.invalid"
    static let scopeMap = [
        "profile":"profile", "timeline":"read:statuses", "bookmarks":"read:bookmarks",
        "save":"write:bookmarks", "publish":"write:statuses"
    ]

    static func present(_ row: inout [String:CJ], selected: Set<String>? = nil) {
        row["mastodon"] = .bool(true)
        row["scopeMap"] = .object(scopeMap.mapValues(CJ.string))
        row["requiredScopes"] = .array([.string("profile")])
        let external = (selected ?? Set(scopeMap.keys)).compactMap { scopeMap[$0] }
        row["externalScopes"] = .array(external.sorted().map(CJ.string))
    }

    static func requested(_ scopes: Set<String>) throws -> Set<String> {
        guard scopes.contains("profile"), scopes.isSubset(of:scopeMap.keys) else { throw Failure.scopes }
        return Set(scopes.compactMap { scopeMap[$0] })
    }

    static func validate(_ account: HostAccount) throws {
        _ = try site(account)
    }

    static func site(_ account: HostAccount) throws -> ServiceEndpoint {
        guard account.entry == "mastodon", account.declaration == account.entry, account.method == "oauth",
              account.origin == origin, !account.privateNetwork, account.expiresAt == nil,
              let address = account.endpoint, let endpoint = try? ServiceInstance(bound:address,privateNetwork:false).endpoint,
              address == "https://" + endpoint.host, endpoint.host.split(separator:".").last?.contains(where:\.isLetter) == true,
              account.subject == "oauth" || validSubject(account.subject,host:endpoint.host)
        else { throw Failure.instance }
        _ = try requested(account.scopes)
        return endpoint
    }

    static func validSubject(_ subject: String, host: String) -> Bool {
        guard subject.hasPrefix(host + ":") else { return false }
        return subject.dropFirst(host.count + 1).wholeMatch(of:/[1-9][0-9]{0,19}/) != nil
    }

    static func trusts(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard package.installation == installation, package.generation != nil, package.manifest.id == "mastodon",
              let source = package.github, source.official, source.repository == "Aides-Project/comp-mastodon",
              source.repositoryID > 0, source.version == package.manifest.version,
              source.digest == package.digest, source.digest == package.source,
              let connector = package.manifest.connectors?.first(where:{ $0.id == "mastodon" }),
              let definition = package.definitions?[connector.entry],
              let descriptor = ComponentServiceSource.source("mastodon"),
              let grant = try? ServiceSourceGrant(source:descriptor,component:"mastodon",definition:definition)
        else { return false }
        return grant.scopes == Set(scopeMap.keys)
    }

    /// The .invalid template is only for displaying capabilities. An actual
    /// attempt reconstructs its own provider before creating the callback.
    static func profile(_ account: HostAccount? = nil) throws -> OAuthProvider {
        let base = try account.map { try site($0).url().absoluteString } ?? origin
        return try OAuthProvider(id:"mastodon",origin:origin,declaration:"mastodon",
            authorize:base + "/oauth/authorize",token:base + "/oauth/token",revoke:base + "/oauth/revoke",
            client:.dynamic(offlineAccess:false,register:{ _,_,_ in throw ComponentAdapterError.denied }),
            scopes:Set(scopeMap.keys),requested:requested,
            verify:{ _ in throw ComponentAdapterError.denied })
    }

    static func requireCurrent(_ provider: OAuthProvider, account: HostAccount, in state: ServerState) throws {
        guard provider.sameAuthorization(as:try profile(account)),
              let package = state.installed?[account.installation.uuidString],
              trusts(package,installation:account.installation) else { throw ComponentAdapterError.denied }
        try account.validateAuthorization(in:state)
    }
}
