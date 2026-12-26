import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupH01SourceTests {
    @Test func rejectProductionKeysAndUnqualifiedManualSubjects() {
        func permits(_ entry: String, _ value: String, _ subject: String) -> Bool {
            ManualConnectionPolicy.validSecret(value,declaration:entry,subject:subject)
        }
        #expect(permits("stripe","rk_test_synthetic","acct_Test"))
        for key in ["sk_test_synthetic","sk_live_synthetic","rk_live_synthetic","rk_test_","rk_test_x:invalid"] {
            #expect(!permits("stripe",key,"acct_Test"))
        }
        #expect(!permits("stripe","rk_test_synthetic","Example Company"))
        let member = String(repeating:"a",count:24)
        #expect(permits("trello","public:synthetic",member))
        #expect(!permits("trello","public:synthetic","username"))
        #expect(!permits("trello","public:synthetic:other",member))
        #expect(permits("sentry","synthetic","123"))
        #expect(permits("sentry","synthetic","99999999999999999999"))
        #expect(!permits("sentry","synthetic","999999999999999999999"))
        #expect(!permits("sentry","synthetic","organization"))
    }

    @Test func separateDavProductsRequireBrowserLogin() throws {
        for (id, component) in [("nextcloud","webdav"),("caldav","calendar"),("carddav","contacts")] {
            let source = try #require(ComponentServiceSource.source(id))
            #expect(source.component == component)
            #expect(source.origin == "https://" + id + ".invalid")
            #expect(source.bound && source.requiresNextcloudLogin)
            #expect(source.validSubject("user-1"))
            for label in [".","..","/user","tenant/user","user\n","",String(repeating:"x",count:256)] {
                #expect(!source.validSubject(label))
            }
            #expect(!ManualConnectionPolicy.validSecret(String(repeating:"x",count:24),declaration:id,subject:"user-1"))
        }
        #expect(ManualConnectionPolicy.validSecret("legacy",declaration:"webdav",subject:"user-1"))
    }

    @Test func botSourceDoesNotAcceptGenericTransportOrCrossPlatformIdentity() throws {
        for id in ["discord","telegram"] {
            let source = try #require(ComponentServiceSource.source(id))
            #expect(source.validSubject("123456"))
            for label in ["@bot","0","001","123:456","-42","18446744073709551616"] {
                #expect(!source.validSubject(label))
            }
            func grant(_ endpoint: ServiceRoute.Endpoint, _ scopes: Set<String>, caller: String = "view") throws {
                let action = ServiceRoute(profile:id,operation:"inbox",action:"read",origin:source.origin,
                    endpoint:endpoint,methods:["token"],scopes:scopes,callers:[caller],inputs:["resource"])
                let definition: CJ = .object([
                    "connections":.array([.object(["id":.string(id),"origin":.string(source.origin)])]),
                    "operations":.array([.object(["id":.string("inbox"),"availability":.array([.string(caller)]),
                        "connection":.string(id),"execution":.object(["adapter":.string("host"),"action":.string("read"),
                            "capability":.string("service"),"profile":.object(["id":.string(id)])])])])
                ])
                _ = try ServiceSourceGrant(source:source,component:"bot-channels",definition:definition,catalog:[action])
            }
            try grant(.specialized,["bot.receive"])
            #expect(throws:ComponentAdapterError.denied) { try grant(.official(source.origin),["bot.receive"]) }
            #expect(throws:ComponentAdapterError.denied) { try grant(.specialized,["bot.send"]) }
            #expect(throws:ComponentAdapterError.denied) { try grant(.specialized,["bot.receive"],caller:"agent") }
        }
        #expect(ManualConnectionPolicy.validSecret("123:synthetic",declaration:"telegram",subject:"123"))
        #expect(!ManualConnectionPolicy.validSecret("123:synthetic",declaration:"telegram",subject:"999"))
    }
}

extension GroupH01SourceTests {
    @Test func separateInstanceAndPortalIdentityProofs() throws {
        let workspace = UUID()
        let mastodon = try GroupMastodonOAuth.profile()
        let namespace = try #require(mastodon.identityNamespace)
        let proof = try #require(try namespace.proof(subject:"a.example.org:5",workspace:workspace))
        #expect(try namespace.proof(subject:"b.example.org:5",workspace:workspace) != proof)
        #expect(try namespace.proof(subject:"oauth",workspace:workspace) == nil)
        #expect(!ManualConnectionPolicy.validSecret("token",declaration:"mastodon",subject:"a.example.org:5"))
        for (id,origin) in [("mastodon","https://mastodon.invalid"),("hubspot","https://mcp.hubspot.com")] {
            #expect(ComponentOAuthService.required(entry:id,declaration:id,origin:origin))
            #expect(ComponentOAuthService.matches(entry:id,declaration:id,origin:origin))
            #expect(!ComponentOAuthService.matches(entry:id,declaration:"other",origin:origin))
        }
        let portal = OAuthIdentityNamespace(provider:"HubSpot",domain:"hubspot")
        let first = try #require(try portal.proof(subject:"123:5",workspace:workspace))
        #expect(try portal.proof(subject:"456:5",workspace:workspace) != first)
        #expect(try portal.proof(subject:"5",workspace:workspace) == nil)
    }
}
