#if DEBUG
@testable import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct GroupRelayOAuthTests {
    typealias Relay = GroupOAuthRelay

    private func row(_ product: ReviewedRelay.Product, testing: Bool = true,
                     client: String? = nil, map: [String:String]? = nil,
                     expires: Date = .now.addingTimeInterval(600),
                     missing: ReviewedRelay.Check? = nil) -> ReviewedRelay {
        let minimal: [String:String] = switch product {
        case .asana: ["users.read":"users:read","workspaces.read":"workspaces:read",
                      "projects.read":"projects:read","tasks.read":"tasks:read"]
        case .jira: ["read":"read:jira-work"]
        case .confluence: ["read":"read:page:confluence","tree":"read:content.metadata:confluence",
                           "space":"read:space:confluence"]
        case .feishu: ["folder.read":"space:document:retrieve"]
        case .lark: ["folder.read":"drive:drive:readonly"]
        case .polar: ["sleep":"sleep:read"]
        case .miro: ["read":"boards:read"]
        case .shopify: ["products":"read_products"]
        }
        let id = product.rawValue
        var checks = Set(ReviewedRelay.Check.allCases)
        if let missing { checks.remove(missing) }
        return ReviewedRelay(product:product,clientID:client ?? "test-"+id,
            endpoint:product == .shopify ? "https://demo.myshopify.com" : nil,
            scopeMap:map ?? minimal,
            repositoryID:818,expires:expires,testing:testing,gateway:"https://relay.example",
            revision:2,checks:checks)
    }

    @Test func exactRelayMappingsAndPrerequisites() throws {
        for product in ReviewedRelay.Product.allCases {
            var full = row(product,map:product.permissions)
            full.protectedOrdersReviewed = product == .shopify
            #expect(full.current())
            for key in product.permissions.keys {
                var altered = full.scopeMap
                altered[key] = "unapproved:scope"
                var forbidden = row(product,map:altered)
                forbidden.protectedOrdersReviewed = product == .shopify
                #expect(!forbidden.current())
            }
        }
        for (product,map) in [(ReviewedRelay.Product.jira,["read":"read:page:confluence"]),
                              (.confluence,["read":"read:confluence-content.all"]),
                              (.asana,["users.read":"users:read"]),(.shopify,["orders":"read_products"])] {
            #expect(!row(product,map:map).current())
        }
    }

    @Test func regionalFolderAndDocumentGrantsAreNotInterchangeable() throws {
        for (product,folder,write) in [(ReviewedRelay.Product.feishu,"space:document:retrieve","docx:document:write_only"),
                                       (.lark,"drive:drive:readonly","docx:document")] {
            let map = ["folder.read":folder,"docs.read":"docx:document:readonly","docs.write":write,
                       "base.read":"bitable:app:readonly","base.create":"base:record:create","base.update":"base:record:update"]
            let config = row(product,map:map)
            let provider = try Relay.profile(config)
            #expect(config.permits(["folder.read"]))
            #expect(config.permits(["folder.read","base.read","base.create"]))
            #expect(config.permits(["folder.read","base.read","base.update"]))
            #expect(config.permits(["folder.read","docs.read","docs.write"]))
            #expect(config.requiredScopes == ["offline_access"])
            #expect(provider.origin == product.origin)
            for invalid: Set<String> in [["docs.read"],["folder.read","docs.write"],
                                         ["folder.read","base.create"],["folder.read","base.update"]] {
                #expect(!config.permits(invalid))
                #expect(!row(product,map:map.filter { invalid.contains($0.key) }).current())
            }
            let other: ReviewedRelay.Product = product == .feishu ? .lark : .feishu
            for key in ["folder.read","docs.write"] {
                var invalid = map
                invalid[key] = other.permissions[key]
                #expect(throws:ComponentAdapterError.denied) { try Relay.profile(row(product,map:invalid)) }
            }
        }
    }

    @Test func reviewAndIssuerIsolation() throws {
        let test = row(.jira), prod = row(.jira,testing:false)
        #expect(ReviewedRelay.validated(production:[prod],fixtures:[test],testing:false).isEmpty)
        #expect(ReviewedRelay.validated(production:[test],fixtures:[],testing:false).isEmpty)
        #expect(ReviewedRelay.validated(production:[],fixtures:[test,test],testing:true).isEmpty)
        #expect(ReviewedRelay.validated(production:[],fixtures:[test],testing:true) == [test])
        for rejected in [row(.lark,missing:.regionalAccess),row(.asana,missing:.distribution),
                         row(.polar,map:["sleep":"profile:read"]),row(.jira,expires:.distantPast),
                         row(.shopify,map:["orders":"read_orders"]),row(.shopify,map:["orders":"read_all_orders"])] {
            #expect(throws:ComponentAdapterError.denied) { try Relay.profile(rejected) }
        }
        var reviewed = row(.shopify,map:["orders":"read_orders"])
        reviewed.protectedOrdersReviewed = true
        #expect(try Relay.profile(reviewed).scopes == ["orders"])
        let jira = try Relay.profile(test), confluence = try Relay.profile(row(.confluence))
        #expect(jira.origin == confluence.origin)
        #expect(!jira.sameAuthorization(as:confluence))
        #expect(jira.identityNamespace != confluence.identityNamespace)
    }

    @Test func eachProductUsesBoundPKCEAndSingleIssuer() async throws {
        let transport = ServiceTransport(loopbackTestAnchor:Data(),port:0)
        for product in ReviewedRelay.Product.allCases {
            let config = row(product), provider = try Relay.profile(config)
            let callback = try OAuthCallback(provider:provider,port:53210,expiry:.now + .seconds(30))
            defer { callback.close() }
            var properties: [String:CJ] = ["id":.id(UUID()),"generation":.id(UUID()),"workspace":.id(UUID()),
                "owner":.id(UUID()),"installation":.id(UUID()),"entry":.string(provider.id),
                "declaration":.string(provider.id),"origin":.string(provider.origin),"name":.string("Test"),
                "subject":.string("oauth"),"method":.string("oauth"),"privateNetwork":.bool(false),
                "permissions":.array(provider.scopes.sorted().map(CJ.string))]
            properties["endpoint"] = config.endpoint.map(CJ.string)
            let account = try HostAccount.decode(.object(properties))
            let (login,_) = try await provider.begin(account,callback:callback,transport:transport)
            let items = try #require(URLComponents(url:login,resolvingAgainstBaseURL:false)?.queryItems)
            let args = Dictionary(uniqueKeysWithValues:items.map { ($0.name,$0.value ?? "") })
            #expect(login.absoluteString.hasPrefix(config.issuer + "/authorize?"))
            #expect(args["client_id"] == config.clientID)
            #expect(args["code_challenge_method"] == "S256")
            #expect(args["code_challenge"] == OAuthProvider.challenge(callback.verifier))
            #expect(args["client_secret"] == nil)
            #expect(args["redirect_uri"] == "http://127.0.0.1:53210/oauth/" + provider.id)
            #expect(Set(args["scope"]?.components(separatedBy:" ") ?? []) == config.requiredScopes.union(config.scopeMap.values))
            let target = provider.callbackPath + "?state=" + callback.state + "&code=fixture&iss="
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + "https://other.example") }
            #expect(try callback.consume(target + config.issuer) == .code("fixture"))
            #expect(throws:ComponentAdapterError.denied) { try callback.consume(target + config.issuer) }
        }
    }

    @Test func miroSelectsOnlyReviewedGrantsAndSentryStaysSeparate() async throws {
        #expect(ReviewedRelay.Product(rawValue:"sentry") == nil)
        #expect(!ReviewedRelay.Product.allCases.contains { $0.origin == "https://sentry.io" })
        for map in [["write":"boards:write"],["read":"boards:write"],["read":"boards:read","admin":"boards:write"],
                    ["read":"boards:read","write":"boards:read"],["read":"boards:read","write":"boards:write","extra":"identity:read"]] {
            #expect(throws:ComponentAdapterError.denied) { try Relay.profile(row(.miro,map:map)) }
        }
        let reader = try Relay.profile(row(.miro))
        let editor = try Relay.profile(row(.miro,map:["read":"boards:read","write":"boards:write"]))
        let transport = ServiceTransport(loopbackTestAnchor:Data(),port:0)
        func begin(_ profile: OAuthProvider, _ scopes: [String]) async throws -> String? {
            let account = try HostAccount.decode(.object(["id":.id(UUID()),"generation":.id(UUID()),
                "workspace":.id(UUID()),"owner":.id(UUID()),"installation":.id(UUID()),
                "entry":.string("miro"),"declaration":.string("miro"),"origin":.string("https://api.miro.com"),
                "name":.string("Test"),"subject":.string("oauth"),"method":.string("oauth"),
                "privateNetwork":.bool(false),"permissions":.array(scopes.map(CJ.string))]))
            let callback = try OAuthCallback(provider:profile,port:53210,expiry:.now + .seconds(30))
            defer { callback.close() }
            let (login,_) = try await profile.begin(account,callback:callback,transport:transport)
            return URLComponents(url:login,resolvingAgainstBaseURL:false)?.queryItems?.first { $0.name == "scope" }?.value
        }
        let readOnly = try await begin(reader,["read"])
        let reduced = try await begin(editor,["read"])
        let editing = try await begin(editor,["read","write"])
        #expect(readOnly == "boards:read")
        #expect(reduced == "boards:read")
        #expect(editing == "boards:read boards:write")
        await #expect(throws:ComponentAdapterError.denied) { try await begin(editor,["write"]) }
        await #expect(throws:ComponentAdapterError.denied) { try await begin(reader,["read","write"]) }
    }

    @Test func tokenAudienceScopesAndGrantChain() throws {
        let config = row(.polar)
        let reply: [String:CJ] = ["access_token":.string("fixture"),"token_type":.string("Bearer"),
            "refresh_token":.string(String(repeating:"a",count:43)),"expires_in":.int(60),
            "iss":.string(config.issuer),"aud":.string(config.clientID),
            "scope":.string("sleep:read"),"sub":.string("polar-" + String(repeating:"p",count:43))]
        try Relay.validate(.object(reply),requested:["sleep:read"],row:config)
        #expect(try Relay.subject(config,document:.object(reply)) == reply["sub"]?.stringValue)
        for (key,value) in ["iss":"https://bad.example","aud":"another","scope":"sleep:read training_sessions:read",
                            "refresh_token":"bad","client_secret":"bad","access_token":"bad value"] {
            var input = reply
            input[key] = .string(value)
            #expect(throws:ComponentAdapterError.denied) {
                try Relay.validate(.object(input),requested:["sleep:read"],row:config)
            }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try Relay.subject(config,document:.object(["jti":.string("token-id")]))
        }
    }

    @Test func tenantAndSiteProof() throws {
        let data: CJ = .object(["code":.int(0),"data":.object(["tenant_key":.string("tenant"),"open_id":.string("ou_user")])])
        #expect(try Relay.subject(row(.feishu),document:data) == "tenant:ou_user")
        #expect(try Relay.subject(row(.jira),document:.object(["account_id":.string("123:abc")])) == "123:abc")
        #expect(try Relay.subject(row(.asana),document:.object(["data":.object(["gid":.string("123")])])) == "123")
        #expect(try Relay.subject(row(.miro),document:.object(["sub":.string("123:456")])) == "123:456")
        let binding = "demo.myshopify.com:123"
        #expect(try Relay.subject(row(.shopify),document:.object(["sub":.string(binding)])) == binding)
        for invalid in ["another.myshopify.com:123","demo.myshopify.com:0","demo.myshopify.com.evil:123"] {
            #expect(throws:ComponentAdapterError.denied) {
                try Relay.subject(row(.shopify),document:.object(["sub":.string(invalid)]))
            }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try Relay.subject(row(.lark),document:.object(["code":.int(0),"data":.object(["open_id":.string("ou_user")])]))
        }
    }
}
#endif
