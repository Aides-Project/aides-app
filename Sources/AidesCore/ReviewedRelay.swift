import Foundation

/// Public identifiers shared by the paired desktop and workspace host. Entries
/// are compiled into the reviewed build. Neither side accepts runtime overrides.
public struct ReviewedRelay: Sendable, Equatable {
    public enum Product: String, CaseIterable, Sendable {
        case asana, jira, confluence, miro, feishu, lark, polar, shopify

        public var component: String {
            switch self {
            case .asana, .jira: "project-management"
            case .feishu, .lark: "lark"
            case .polar: "health"
            default: rawValue
            }
        }

        public var origin: String {
            switch self {
            case .asana: "https://app.asana.com"
            case .jira, .confluence: "https://api.atlassian.com"
            case .miro: "https://api.miro.com"
            case .feishu: "https://open.feishu.cn"
            case .lark: "https://open.larksuite.com"
            case .polar: "https://www.polaraccesslink.com"
            case .shopify: "https://shopify.invalid"
            }
        }
    }

    enum Check: Hashable, CaseIterable, Sendable {
        case delegated, identity, regionalAccess, adminAccess, humanOnly, scopeMapping
        case confidentialExchange, loopbackPKCE, withdrawal, expiry, distribution
    }
    public let product: Product
    public let clientID: String
    public let endpoint: String?
    public let scopeMap: [String:String]
    public let repositoryID: Int
    public let expires: Date
    let testing: Bool
    let gateway: String
    let revision: Int
    let checks: Set<Check>
    var protectedOrdersReviewed = false

    public var requiredScopes: Set<String> {
        switch product {
        case .jira, .confluence: ["read:me","offline_access"]
        case .feishu, .lark: ["offline_access"]
        default: []
        }
    }

    public var issuer: String {
        let environment = testing ? "testing" : "production"
        return "\(gateway)/oauth/v1/\(environment)/\(product.rawValue)/\(revision)"
    }

    public var reviewID: String {
        "\(product.rawValue).\(testing ? "testing" : "production").\(revision)"
    }

    public func current(at now: Date = .now) -> Bool {
        guard expires > now, checks == Set(Check.allCases), repositoryID > 0, revision > 0,
              gateway.wholeMatch(of:#/https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}/#) != nil,
              clientID.wholeMatch(of:/[A-Za-z0-9_-]{8,128}/) != nil,
              (1...64).contains(scopeMap.count), Set(scopeMap.values).isDisjoint(with:requiredScopes),
              scopeMap.allSatisfy({ key,value in
                  key.wholeMatch(of:/[a-z][a-z0-9._-]{0,127}/) != nil &&
                  value.wholeMatch(of:/[a-zA-Z0-9_.:-]{1,128}/) != nil
              }) else { return false }
        if product == .shopify {
            guard endpoint?.wholeMatch(of:#/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/#) != nil,
                  Set(scopeMap.values).isSubset(of:["read_products","read_inventory","read_locations","read_orders"]),
                  !scopeMap.values.contains("read_orders") || protectedOrdersReviewed else { return false }
        } else if endpoint != nil { return false }
        // A single public relay identity can offer two independently
        // provisioned Miro applications. Write access always includes read.
        if product == .miro {
            return scopeMap == ["read":"boards:read"] ||
                scopeMap == ["read":"boards:read","write":"boards:write"]
        }
        if product == .polar {
            let allowed = ["sleep":"sleep:read","training":"training_sessions:read"]
            guard scopeMap.allSatisfy({ allowed[$0.key] == $0.value }) else { return false }
        }
        return true
    }

    private static let production: [ReviewedRelay] = []
    #if DEBUG && !AIDES_RELEASE_BUILD
    private static let fixtures: [ReviewedRelay] = []
    #endif

    public static var installed: [ReviewedRelay] {
        #if DEBUG && !AIDES_RELEASE_BUILD && AIDES_OAUTH_TESTING
        return validated(production:production,fixtures:fixtures,testing:true)
        #elseif DEBUG && !AIDES_RELEASE_BUILD
        return []
        #else
        return validated(production:production,fixtures:[],testing:false)
        #endif
    }

    static func validated(production: [ReviewedRelay], fixtures: [ReviewedRelay], testing: Bool) -> [ReviewedRelay] {
        let all = production + fixtures
        let rows = testing ? fixtures : production
        return rows.filter { row in
            row.testing == testing && row.current() &&
            all.count(where:{ $0.clientID.lowercased() == row.clientID.lowercased() }) == 1 &&
            rows.count(where:{ $0.product == row.product }) == 1 &&
            !all.contains(where:{
                ($0.gateway == row.gateway && $0.testing != row.testing) ||
                ($0.repositoryID == row.repositoryID && $0.product.component != row.product.component)
            })
        }
    }
}
