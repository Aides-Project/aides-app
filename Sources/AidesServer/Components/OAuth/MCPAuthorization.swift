import AidesCore
import Foundation

/// Host-authored pins. There is no initializer from a component, a login request
/// or a discovery response. Only the exact approved installation can use a pin.
struct MCPAuthorization: Sendable, Equatable {
    enum Client: Encodable, Equatable, Sendable {
        case registered(String), metadata(String), dynamic(String)
    }

    struct Review: Encodable, Equatable, Sendable {
        let component: String
        let repositoryID: Int
    }

    struct Instance: Encodable, Equatable, Sendable {
        let base: String
        let privateNetwork: Bool
    }

    private struct Pins: Encodable, Equatable, Sendable {
        let id, resource, issuer, authorize, token: String
        let revoke: String?
        let client: Client
        let scopes: [String:String]
        let review: Review?
        let instance: Instance?
    }
    private let pins: Pins
    private let instanceRoot: ServiceEndpoint?
    let origin: String
    var resource: String { pins.resource }
    var scopes: [String:String] { pins.scopes }
    var id: String { pins.id }
    var issuer: String { pins.issuer }
    var authorize: String { pins.authorize }
    var token: String { pins.token }
    var revoke: String? { pins.revoke }
    var client: Client { pins.client }
    var hasInstallerReview: Bool { pins.review != nil }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.pins == rhs.pins }
    func digest() throws -> String { try TaskBasis.fingerprint(pins) }

    init(id: String, resource: String, issuer: String, authorize: String, token: String,
         revoke: String? = nil, client: Client, scopes: [String:String],
         review: Review? = nil, instance: Instance? = nil) throws {
        guard !scopes.isEmpty, Set(scopes.values).count == scopes.count,
              scopes.values.allSatisfy(Self.validScope), !issuer.hasSuffix("/"),
              !resource.hasSuffix("/"), authorize != token
        else { throw ComponentAdapterError.invalid }
        if let review {
            guard review.repositoryID > 0, PackageContract.validID(review.component)
            else { throw ComponentAdapterError.invalid }
        }
        let server = try ServiceEndpoint(bound:resource,privateNetwork:instance?.privateNetwork ?? false)
        if let instance {
            guard !ComponentOAuthService.required(entry:"",declaration:"",origin:resource),
                  !ComponentServiceSource.reserves(resource) else { throw ComponentAdapterError.invalid }
            // This is the only bound MCP service. The main /api/mcp URL is
            // deliberately not interchangeable with its Device control URL.
            guard id == "homeassistant", issuer == instance.base, resource == instance.base + "/api/mcp/assist",
                  authorize == issuer + "/auth/authorize", token == issuer + "/auth/token",
                  revoke == nil, case .metadata = client else { throw ComponentAdapterError.invalid }
            origin = "https://homeassistant.invalid"
            instanceRoot = try ServiceEndpoint(bound:"https://" + server.authority,privateNetwork:instance.privateNetwork)
        } else {
            guard id != "homeassistant", server.authority == server.host else { throw ComponentAdapterError.invalid }
            origin = "https://" + server.host
            if ComponentOAuthService.required(entry:id,declaration:id,origin:resource) {
                guard ComponentOAuthService.mcpOrigins[id] == origin else { throw ComponentAdapterError.invalid }
            }
            instanceRoot = nil
        }
        pins = Pins(id:id,resource:resource,issuer:issuer,authorize:authorize,token:token,revoke:revoke,
                    client:client,scopes:scopes,review:review,instance:instance)
        for address in [resource,issuer,authorize,token,revoke].compactMap({ $0 }) {
            _ = try endpoint(address)
        }
        switch client {
        case .registered(let value):
            try HostAccount.validate(value,limit:1024)
            guard !value.contains("://") else { throw ComponentAdapterError.invalid }
        case .metadata(let url):
            let document = try Self.official(url)
            guard try document.url().path.count > 1 else { throw ComponentAdapterError.invalid }
        case .dynamic(let url):
            _ = try Self.official(url)
        }
    }

    static func validScope(_ scope: String) -> Bool {
        (1...256).contains(scope.utf8.count) &&
            scope.utf8.allSatisfy { (33...126).contains($0) && ![34,44,92].contains($0) }
    }

    static func official(_ url: String) throws -> ServiceEndpoint {
        let endpoint = try ServiceEndpoint(official:url)
        try canonical(url,on:endpoint)
        return endpoint
    }

    private static func canonical(_ url: String, on endpoint: ServiceEndpoint) throws {
        guard endpoint.scheme == "https", url.hasPrefix("https://" + endpoint.authority),
              url.utf8.count <= 2048, !url.contains("%"), url.utf8.allSatisfy({ (33...126).contains($0) }),
              try endpoint.url().absoluteString == url,
              !["gmailmcp.googleapis.com","drivemcp.googleapis.com"].contains(endpoint.host)
        else { throw ComponentAdapterError.invalid }
    }

    func endpoint(_ url: String) throws -> ServiceEndpoint {
        guard [resource,issuer,authorize,token,revoke].contains(url) else { throw ComponentAdapterError.denied }
        return try discoveryEndpoint(url)
    }

    /// Discovery paths are generated locally, including RFC 8414 paths that
    /// insert .well-known ahead of a tenant. Never use a challenge as a URL.
    func discoveryEndpoint(_ url: String) throws -> ServiceEndpoint {
        guard let instanceRoot else { return try Self.official(url) }
        let target = try instanceRoot.sharingPeer(at:url)
        try Self.canonical(url,on:target)
        return target
    }

    func trusts(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard let review = pins.review, package.installation == installation, package.generation != nil,
              package.manifest.id == review.component, let source = package.github, source.official,
              source.repository == "Aides-Project/comp-" + review.component,
              source.repositoryID == review.repositoryID, source.version == package.manifest.version,
              package.digest == source.digest, source.digest == package.source,
              let connector = package.manifest.connectors?.first(where:{ $0.id == id }),
              let definition = package.definitions?[connector.entry],
              definition["connections"]?.list.filter({ $0["id"] == .string(id) }).map({ $0["origin"] }) == [.string(origin)],
              definition["operations"]?.list.contains(where:{
                  $0["connection"] == .string(id) && $0["execution"]?["adapter"] == .string("host") &&
                  $0["execution"]?["profile"]?["id"] == .string(id)
              }) == true else { return false }
        return true
    }

    func matches(_ account: HostAccount) -> Bool {
        account.method == "oauth" && account.entry == id && account.declaration == id && account.origin == origin &&
        !account.scopes.isEmpty && account.scopes.isSubset(of:scopes.keys) && account.endpoint == pins.instance?.base &&
        account.privateNetwork == (pins.instance?.privateNetwork ?? false)
    }

    func profile() throws -> OAuthProvider {
        // Even pre-registered clients pass discovery before any browser launch.
        // The provider supplies a per-attempt lease check for every request.
        try OAuthProvider(id:id,origin:origin,declaration:id,authorize:authorize,token:token,revoke:revoke,
            issuer:issuer,client:.dynamic(offlineAccess:false,register:{ _,_,_ in throw ComponentAdapterError.denied }),
            scopes:Set(scopes.keys),parameters:["resource":resource],mcp:self,
            requested:{ selected in
                try Set(selected.map { key in
                    guard let value = scopes[key] else { throw ComponentAdapterError.denied }
                    return value
                })
            },granted:{ response,requested in
                try validateGrant(response,requested:requested)
                return requested
            },verify:{ proof in
                try await proof.check()
                guard let subject = proof.response["sub"]?.stringValue, subject != "oauth",
                      !subject.contains("@") else { throw ComponentAdapterError.denied }
                try HostAccount.validate(subject,limit:512)
                return subject
            })
    }

    /// Only authoritative token-endpoint fields are considered. Never derive
    /// identity or audience from an unverified JWT payload or a tool response.
    func validateGrant(_ body: CJ, requested: Set<String>) throws {
        guard let text = body["scope"]?.stringValue, try Self.parseScopes(text) == requested,
              body["iss"] == nil || body["iss"] == .string(issuer),
              body["aud"] != nil || body["resource"] != nil,
              let access = body["access_token"]?.stringValue, access != body["refresh_token"]?.stringValue,
              access.wholeMatch(of:#/[A-Za-z0-9._~+\/-]+=*/#) != nil
        else { throw ComponentAdapterError.denied }
        for key in ["aud","resource"] where body[key] != nil {
            guard body[key] == .string(resource) || body[key] == .array([.string(resource)])
            else { throw ComponentAdapterError.denied }
        }
    }

    static func parseScopes(_ text: String) throws -> Set<String> {
        let names = text.components(separatedBy:" ")
        guard Set(names).count == names.count, names.allSatisfy(validScope)
        else { throw ComponentAdapterError.denied }
        return Set(names)
    }
}
