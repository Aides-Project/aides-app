import AidesCore
import Foundation

/// Audited public desktop clients only. No package, device or workspace
/// setting can provide a client ID, token endpoint or arbitrary permission.
enum EcosystemGoogleOAuth {
    enum Product: String, CaseIterable, Sendable {
        case calendar = "googlecalendar", tasks = "googletasks"
        case docs = "googledocs", sheets = "googlesheets", slides = "googleslides"
        case youtube, books = "googlebookslibrary"

        var component: String {
            switch self {
            case .calendar: "calendar"
            case .tasks: "tasks"
            case .docs: "documents"
            case .sheets: "spreadsheets"
            case .slides: "presentations"
            case .youtube: "youtube"
            case .books: "books"
            }
        }

        var workspace: Bool { self != .youtube && self != .books }
        var file: Bool { self == .docs || self == .sheets || self == .slides }

        func origin(agent: Bool) -> String {
            let service = workspace ? String(rawValue.dropFirst("google".count)) : component
            let host = agent ? service + "mcp" : (self == .calendar ? "www" : service)
            return "https://" + host + ".googleapis.com"
        }

        var permissions: [String:String] {
            let suffixes: [String:String] = switch self {
            case .calendar: ["calendars":"calendar.calendarlist.readonly","read":"calendar.events.readonly",
                             "busy":"calendar.events.freebusy","write":"calendar.events"]
            case .tasks: ["read":"tasks.readonly","write":"tasks"]
            case .docs, .sheets, .slides: ["file":"drive.file"]
            case .youtube: ["read":"youtube.readonly","write":"youtube.force-ssl"]
            case .books: ["library":"books"]
            }
            return suffixes.mapValues { "https://www.googleapis.com/auth/" + $0 }
        }
    }

    struct Registration: Sendable {
        let product: Product
        let agent: Bool
        let environment: TrustedOAuth.Environment
        let repositoryID: Int
        let clientID: String
        let reference: Int
        let checks: Set<TrustedOAuth.Check>
        /// Approved remote scope ceiling, including openid. The user's
        /// selection may be narrower and is verified on every exchange.
        let scopes: Set<String>

        var id: String { product.rawValue + (agent ? "agent" : "") }
        var project: Substring { clientID.prefix { $0 != "-" } }

        var requiredChecks: Set<TrustedOAuth.Check> {
            var result: Set<TrustedOAuth.Check> = [
                .publicClient,.loopbackPKCE,.identity,.refresh,.revocation,.distribution,
                .limitedUse,.regionalAccess,.apiPermissions,.scopeMapping,.verifiedDeletion
            ]
            if product.workspace { result.formUnion([.adminAccess,.standardTier]) }
            if product.file { result.formUnion([.driveAPI,.picker]) }
            if agent { result.formUnion([.agentClient,.mcpAPI]) }
            else { result.insert(.humanOnly) }
            return result
        }

        fileprivate func provider() throws -> OAuthProvider {
            let map = product.permissions.filter { scopes.contains($0.value) }
            guard !agent || product.workspace, checks == requiredChecks,
                  clientID.wholeMatch(of:/[1-9][0-9]{0,19}-[a-z0-9]{1,128}\.apps\.googleusercontent\.com/) != nil,
                  !map.isEmpty, Set(map.values).union(["openid"]) == scopes,
                  map["write"] == nil || map["read"] != nil, reference > 0
            else { throw ComponentAdapterError.unavailable }
            let review = try EcosystemOAuthReview(family:.google,component:product.component,
                repositoryID:repositoryID,scopeMap:map,requiredScopes:["openid"],
                reviewID:"\(id).\(environment.rawValue).\(reference)")
            return try OAuthProvider(id:id,origin:product.origin(agent:agent),declaration:id,
                authorize:"https://accounts.google.com/o/oauth2/v2/auth",
                token:"https://oauth2.googleapis.com/token",revoke:"https://oauth2.googleapis.com/revoke",
                issuer:"https://accounts.google.com",client:.registered(clientID),
                scopes:Set(map.keys),rotating:false,
                parameters:["access_type":"offline","include_granted_scopes":"false","prompt":"select_account consent"],
                ecosystem:review,requested:{ selected in
                    guard !selected.contains("write") || selected.contains("read") else { throw ComponentAdapterError.denied }
                    return try review.requested(selected)
                },granted:{ response,expected in
                    guard let scope = response["scope"]?.stringValue else { throw ComponentAdapterError.denied }
                    let values = scope.components(separatedBy:" ")
                    guard values.count == expected.count, Set(values) == expected else { throw ComponentAdapterError.denied }
                    return expected
                },verify:{ proof in
                    try await EcosystemGoogleIdentity.verify(proof,client:clientID)
                })
        }
    }

    // Reviewed source only, following TrustedOAuth.buildEnvironment.
    private static let production: [Registration] = []
    #if DEBUG && !AIDES_RELEASE_BUILD
    private static let testing: [Registration] = []
    #endif

    static var installed: [OAuthProvider] {
        guard let environment = TrustedOAuth.buildEnvironment else { return [] }
        #if DEBUG && !AIDES_RELEASE_BUILD
        return profiles(production + testing,environment:environment)
        #else
        return profiles(production,environment:environment)
        #endif
    }

    static func profiles(_ catalog: [Registration], environment: TrustedOAuth.Environment) -> [OAuthProvider] {
        // Revocation can span the entire Cloud project. Block all colliding
        // rows, including other environments and existing Gmail/Drive grants.
        let legacy = Set((TrustedOAuth.production + TrustedOAuth.testing).compactMap { $0.registration.googleProject })
        let selected = catalog.filter { $0.environment == environment }
        return selected.compactMap { row in
            guard !legacy.contains(row.project),
                  catalog.count(where:{ $0.project == row.project }) == 1,
                  selected.count(where:{ $0.id == row.id }) == 1 else { return nil }
            return try? row.provider()
        }
    }
}
