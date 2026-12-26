import AidesCore
import Foundation

/// Pins an audited native client to one connector and one official package.
/// Reviews come only from the host build, never the package or login request.
struct EcosystemOAuthReview: Sendable, Equatable {
    enum Family: String, CaseIterable, Sendable { case google, microsoft, relay, xero }

    let family: Family
    let component: String
    let repositoryID: Int
    let scopeMap: [String:String]
    let requiredScopes: Set<String>
    let reviewID: String
    let endpoint: String?
    let expiresAt: Date?
    var current: Bool { expiresAt.map { $0 > .now } ?? true }

    static var installed: [OAuthProvider] {
        let all = EcosystemGoogleOAuth.installed + EcosystemGraphOAuth.installed + GroupOAuthRelay.installed + GroupXeroOAuth.installed
        // Distinct product grants cannot share a public desktop registration.
        let clients = Dictionary(grouping:all.compactMap(\.registeredClientID),by:{ $0 })
        return all.filter {
            guard $0.ecosystem != nil, let id = $0.registeredClientID else { return false }
            return clients[id]?.count == 1
        }
    }

    init(family: Family, component: String, repositoryID: Int, scopeMap: [String:String],
         requiredScopes: Set<String> = [], reviewID: String, endpoint: String? = nil, expiresAt: Date? = nil) throws {
        guard (family == .relay || family == .xero) == (expiresAt != nil),
              expiresAt.map({ $0 > Date.now && $0.timeIntervalSince1970.isFinite }) != false
        else { throw ComponentAdapterError.invalid }
        self.expiresAt = expiresAt
        if family == .relay && component == "shopify" {
            guard let endpoint,
                  endpoint.wholeMatch(of:#/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/#) != nil
            else { throw ComponentAdapterError.invalid }
        } else if endpoint != nil { throw ComponentAdapterError.invalid }
        self.endpoint = endpoint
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
            return EcosystemGoogleOAuth.Product.reviewed(entry)?.component
        case .xero: return entry == "xero" ? "xero" : nil
        case .relay: return ReviewedRelay.Product(rawValue:entry)?.component
        case .microsoft:
            return ["outlookcalendar":"calendar","mstodo":"tasks","onenote":"notes"][entry]
        }
    }

    static func requiresReview(_ entry: String) -> Bool {
        Family.allCases.contains { product(entry,family:$0) != nil }
    }

    static func acceptsGraph(entry: String, declaration: String, origin: String) -> Bool {
        entry == declaration && origin == OutlookOAuth.origin && product(entry,family:.microsoft) != nil
    }

    func permits(id: String, origin: String, declaration: String, scopes: Set<String>) -> Bool {
        guard current, id == declaration, Self.product(id,family:family) == component,
              Set(scopeMap.keys) == scopes else { return false }
        switch family {
        case .xero:
            return reviewID.hasPrefix("xero.") && origin == XeroAppLink.origin &&
                scopeMap == XeroAppLink.scopeMap && requiredScopes == XeroAppLink.requiredScopes
        case .relay:
            return reviewID.hasPrefix(id + ".") && ReviewedRelay.Product(rawValue:id)?.origin == origin
        case .microsoft: return Self.acceptsGraph(entry:id,declaration:declaration,origin:origin)
        case .google:
            if ["blogger","googlehealth","searchconsole","searchconsoleagent","ga4","ga4agent"].contains(id),
               !reviewID.hasPrefix(id + ".") { return false }
            return origin == EcosystemGoogleOAuth.Product.reviewed(id)?.origin(agent:id.hasSuffix("agent"))
        }
    }

    func requested(_ selected: Set<String>) throws -> Set<String> {
        guard family != .xero || selected.contains("invoices.read"), !selected.isEmpty, selected.isSubset(of:scopeMap.keys) else { throw ComponentAdapterError.denied }
        return Set(selected.compactMap { scopeMap[$0] }).union(requiredScopes)
    }

    func digest() throws -> String {
        var fields = [family.rawValue,component,String(repositoryID),reviewID,
                      try TaskBasis.fingerprint(scopeMap),requiredScopes.sorted().joined(separator:" ")]
        // Preserve existing grants. A tenant-specific client also binds the
        // exact reviewed host across browser return, refresh and withdrawal.
        if let endpoint { fields.append(endpoint) }
        if let expiresAt { fields.append(String(expiresAt.timeIntervalSince1970)) }
        return try TaskBasis.fingerprint(fields)
    }

    func trusts(_ provider: OAuthProvider, package: InstalledComponent, installation: UUID) -> Bool {
        guard current, provider.ecosystem == self,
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
        guard account.method == "oauth", account.endpoint == endpoint, !account.privateNetwork,
              account.entry == provider.id, account.declaration == provider.declaration,
              account.origin == provider.origin, let package = state.installed?[account.installation.uuidString],
              trusts(provider,package:package,installation:account.installation)
        else { throw ComponentAdapterError.denied }
        _ = try requested(account.scopes)
        try account.validateAuthorization(in:state)
    }
}
