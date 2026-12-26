import AidesCore
import Foundation

/// Pins an audited native client to one connector and one official package.
/// Reviews come only from the host build, never the package or login request.
struct EcosystemOAuthReview: Sendable, Equatable {
    enum Family: String, Sendable { case google, microsoft }

    let family: Family
    let component: String
    let repositoryID: Int
    let scopeMap: [String:String]
    let requiredScopes: Set<String>
    let reviewID: String

    static var installed: [OAuthProvider] {
        let all = EcosystemGoogleOAuth.installed + EcosystemGraphOAuth.installed
        // Distinct product grants cannot share a public desktop registration.
        let clients = Dictionary(grouping:all.compactMap(\.registeredClientID),by:{ $0 })
        return all.filter {
            guard $0.ecosystem != nil, let id = $0.registeredClientID else { return false }
            return clients[id]?.count == 1
        }
    }

    init(family: Family, component: String, repositoryID: Int, scopeMap: [String:String],
         requiredScopes: Set<String> = [], reviewID: String) throws {
        try HostAccount.validate(reviewID,limit:256)
        let external = Set(scopeMap.values).union(requiredScopes)
        guard PackageContract.validID(component), repositoryID > 0, (1...128).contains(scopeMap.count),
              scopeMap.keys.allSatisfy({ $0.wholeMatch(of:/[a-z][a-z0-9._-]{0,127}/) != nil }),
              external.count <= 128, external.allSatisfy({ value in
                  (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
                      (33...126).contains($0) && ![34,44,92].contains($0)
                  }
              }) else { throw ComponentAdapterError.invalid }
        self.family = family
        self.component = component
        self.repositoryID = repositoryID
        self.scopeMap = scopeMap
        self.requiredScopes = requiredScopes
        self.reviewID = reviewID
    }

    private static func product(_ entry: String, family: Family) -> String? {
        switch family {
        case .google:
            if entry == "youtubeagent" || entry == "googlebookslibraryagent" { return nil }
            let service = entry.hasSuffix("agent") ? String(entry.dropLast(5)) : entry
            return ["googlecalendar":"calendar","googletasks":"tasks","googledocs":"documents",
                    "googlesheets":"spreadsheets","googleslides":"presentations","youtube":"youtube",
                    "googlebookslibrary":"books"][service]
        case .microsoft:
            return ["outlookcalendar":"calendar","mstodo":"tasks","onenote":"notes"][entry]
        }
    }

    static func requiresReview(_ entry: String) -> Bool {
        product(entry,family:.google) != nil || product(entry,family:.microsoft) != nil
    }

    static func acceptsGraph(entry: String, declaration: String, origin: String) -> Bool {
        entry == declaration && origin == OutlookOAuth.origin && product(entry,family:.microsoft) != nil
    }

    func permits(id: String, origin: String, declaration: String, scopes: Set<String>) -> Bool {
        guard id == declaration, Self.product(id,family:family) == component,
              Set(scopeMap.keys) == scopes else { return false }
        switch family {
        case .microsoft: return Self.acceptsGraph(entry:id,declaration:declaration,origin:origin)
        case .google:
            let hosts = ["googlecalendar":"www","googletasks":"tasks","googledocs":"docs",
                         "googlesheets":"sheets","googleslides":"slides","youtube":"youtube",
                         "googlebookslibrary":"books","googlecalendaragent":"calendarmcp",
                         "googletasksagent":"tasksmcp","googledocsagent":"docsmcp",
                         "googlesheetsagent":"sheetsmcp","googleslidesagent":"slidesmcp"]
            guard let host = hosts[id] else { return false }
            return origin == "https://" + host + ".googleapis.com"
        }
    }

    func requested(_ selected: Set<String>) throws -> Set<String> {
        guard !selected.isEmpty, selected.isSubset(of:scopeMap.keys) else { throw ComponentAdapterError.denied }
        return Set(selected.compactMap { scopeMap[$0] }).union(requiredScopes)
    }

    func digest() throws -> String {
        try TaskBasis.fingerprint([family.rawValue,component,String(repositoryID),reviewID,
                                   TaskBasis.fingerprint(scopeMap),requiredScopes.sorted().joined(separator:" ")])
    }

    func trusts(_ provider: OAuthProvider, package: InstalledComponent, installation: UUID) -> Bool {
        guard provider.ecosystem == self,
              package.installation == installation, package.generation != nil,
              package.manifest.id == component, let source = package.github, source.official,
              source.repository == "Aides-Project/comp-" + component, source.repositoryID == repositoryID,
              source.version == package.manifest.version, source.digest == package.digest, source.digest == package.source,
              let connector = package.manifest.connectors?.first(where:{ $0.id == provider.id }),
              let definition = package.definitions?[connector.entry],
              definition["connections"]?.list.filter({ $0["id"] == .string(provider.id) })
                .map({ $0["origin"] }) == [.string(provider.origin)],
              definition["operations"]?.list.contains(where:{
                  $0["execution"]?["adapter"] == .string("host") && $0["connection"] == .string(provider.id) &&
                  $0["execution"]?["profile"]?["id"] == .string(provider.id)
              }) == true else { return false }
        return true
    }

    func requireCurrent(_ provider: OAuthProvider, account: HostAccount, in state: ServerState) throws {
        guard account.method == "oauth", account.endpoint == nil, !account.privateNetwork,
              account.entry == provider.id, account.declaration == provider.declaration,
              account.origin == provider.origin, let package = state.installed?[account.installation.uuidString],
              trusts(provider,package:package,installation:account.installation)
        else { throw ComponentAdapterError.denied }
        _ = try requested(account.scopes)
        try account.validateAuthorization(in:state)
    }
}
