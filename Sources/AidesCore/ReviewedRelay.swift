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

        /// Keep service names and remote permissions coupled even when two
        /// products share a component, an issuer or almost identical APIs.
        var permissions: [String:String] {
            switch self {
            case .asana:
                ["users.read":"users:read", "workspaces.read":"workspaces:read",
                 "projects.read":"projects:read", "tasks.read":"tasks:read",
                 "tasks.write":"tasks:write", "stories.read":"stories:read", "stories.write":"stories:write"]
            case .jira:
                ["read":"read:jira-work", "users":"read:jira-user", "write":"write:jira-work"]
            case .confluence:
                ["read":"read:page:confluence", "tree":"read:content.metadata:confluence",
                 "space":"read:space:confluence", "search":"read:content-details:confluence",
                 "write":"write:page:confluence"]
            case .feishu, .lark:
                ["folder.read":self == .feishu ? "space:document:retrieve" : "drive:drive:readonly",
                 "docs.read":"docx:document:readonly",
                 "docs.write":self == .feishu ? "docx:document:write_only" : "docx:document",
                 "base.read":"bitable:app:readonly", "base.create":"base:record:create",
                 "base.update":"base:record:update"]
            case .miro:
                ["read":"boards:read", "write":"boards:write"]
            case .polar:
                ["sleep":"sleep:read", "training":"training_sessions:read"]
            case .shopify:
                ["products":"read_products", "inventory":"read_inventory",
                 "locations":"read_locations", "orders":"read_orders"]
            }
        }

        /// Check prerequisites without silently adding any permissions.
        func hasPrerequisites(_ selection: Set<String>) -> Bool {
            guard !selection.isEmpty else { return false }
            switch self {
            case .feishu, .lark:
                return selection.contains("folder.read") &&
                    (!selection.contains("docs.write") || selection.contains("docs.read")) &&
                    (selection.isDisjoint(with:["base.create","base.update"]) || selection.contains("base.read"))
            case .asana:
                return selection.isSuperset(of:["users.read","workspaces.read","projects.read","tasks.read"]) &&
                    (!selection.contains("stories.write") || selection.contains("stories.read"))
            case .jira, .miro: return selection.contains("read")
            case .confluence: return selection.isSuperset(of:["read","tree","space"])
            case .polar, .shopify: return true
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
              product.hasPrerequisites(Set(scopeMap.keys)) else { return false }
        let permissions = product.permissions
        guard scopeMap.allSatisfy({ permissions[$0.key] == $0.value }) else { return false }
        if product == .shopify {
            return endpoint?.wholeMatch(of:#/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/#) != nil &&
                (scopeMap["orders"] == nil || protectedOrdersReviewed)
        }
        return endpoint == nil
    }

    /// The same test gates both the initiating desktop and the host exchange.
    public func permits(_ selected: Set<String>, at now: Date = .now) -> Bool {
        current(at:now) && selected.isSubset(of:scopeMap.keys) && product.hasPrerequisites(selected)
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
