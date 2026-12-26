import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupMastoAuthTests {
    typealias Login = GroupMastodonOAuth

    static func account(_ endpoint: String = "https://api.example.com", subject: String = "oauth",
                        scopes: [String] = ["profile", "timeline"], base: HostAccount? = nil,
                        local: Bool = false) throws -> HostAccount {
        let row: CJ = .object([
            "id":.id(UUID()), "generation":.id(base?.generation ?? UUID()),
            "workspace":.id(base?.workspace ?? UUID()), "owner":.id(base?.owner ?? UUID()),
            "installation":.id(base?.installation ?? UUID()), "entry":.string("mastodon"),
            "declaration":.string("mastodon"), "origin":.string(Login.origin), "name":.string("Test"),
            "subject":.string(subject), "method":.string("oauth"), "endpoint":.string(endpoint),
            "privateNetwork":.bool(local), "permissions":.array(scopes.map(CJ.string))
        ])
        return try HostAccount.decode(row)
    }

    @Test func instanceAndScopeBoundary() throws {
        for invalid in ["https://api.example.com:443","https://api.example.com/","https://api.example.com/cloud",
                        "https://user@api.example.com","https://api.example.com?site=other","https://API.example.com",
                        "https://[::1]","https://192.168.2.3","https://1.1.1.1","https://localhost",
                        "http://api.example.com","https://api.local","https://mastodon.invalid"] {
            #expect(throws:Login.Failure.instance) { try Login.validate(Self.account(invalid)) }
        }
        #expect(throws:Login.Failure.instance) { try Login.validate(Self.account(local:true)) }
        for bad in ["else.example.com:7","api.example.com:07","api.example.com:0","api.example.com:7:8"] {
            #expect(throws:Login.Failure.instance) { try Login.validate(Self.account(subject:bad)) }
        }
        try Login.validate(Self.account(subject:"api.example.com:7"))
        #expect(throws:Login.Failure.scopes) { try Login.validate(Self.account(scopes:["timeline"])) }
        #expect(throws:Login.Failure.scopes) { try Login.validate(Self.account(scopes:["profile","write"])) }
        let limited = try Login.requested(["profile","save"])
        #expect(limited == ["profile","write:bookmarks"])
        var row = [String:CJ]()
        Login.present(&row,selected:["profile","bookmarks"])
        #expect(row["externalScopes"] == .array([.string("profile"),.string("read:bookmarks")]))
        let profile = try Login.profile(Self.account())
        #expect(profile.authorizationURL == "https://api.example.com/oauth/authorize")
        #expect(try !profile.sameAuthorization(as:Login.profile()))
        #expect(try !profile.sameAuthorization(as:Login.profile(Self.account("https://auth.example.com"))))
    }
}

extension GroupMastoAuthTests {
    @Test func rejectUnverifiedMetadataAndCredentials() throws {
        let account = try Self.account()
        let endpoint = try Login.site(account)
        let scopes = try Login.requested(account.scopes)
        let base = "https://api.example.com"
        let fields: [String:CJ] = [
            "issuer":.string(base + "/"),"authorization_endpoint":.string(base + "/oauth/authorize"),
            "token_endpoint":.string(base + "/oauth/token"),"revocation_endpoint":.string(base + "/oauth/revoke"),
            "app_registration_endpoint":.string(base + "/api/v1/apps"),"response_types_supported":.array([.string("code")]),
            "scopes_supported":.array(scopes.sorted().map(CJ.string)),"code_challenge_methods_supported":.array([.string("S256")]),
            "grant_types_supported":.array([.string("authorization_code")]),
            "token_endpoint_auth_methods_supported":.array([.string("client_secret_post")])
        ]
        try Login.checkMetadata(.object(fields),site:endpoint,scopes:scopes)
        for key in ["issuer","authorization_endpoint","token_endpoint","revocation_endpoint","app_registration_endpoint"] {
            var changed = fields
            changed[key] = .string("https://auth.example.com/")
            #expect(throws:Login.Failure.metadata) {
                try Login.checkMetadata(.object(changed),site:endpoint,scopes:scopes)
            }
        }
        for version in ["4.2.99","04.2.0","nightly","4.3","4.3.1+malformed@"] {
            #expect(throws:Login.Failure.version) {
                try Login.checkInstance(.object(["domain":.string(endpoint.host),"version":.string(version)]),site:endpoint)
            }
        }
        #expect(throws:Login.Failure.instance) {
            try Login.checkInstance(.object(["domain":.string("other.example"),"version":.string("4.4.1")]),site:endpoint)
        }
        try Login.checkInstance(.object(["domain":.string(endpoint.host),"version":.string("4.5.0-nightly.2025-07-11")]),site:endpoint)
        let pending = Login.Credential(secret:String(repeating:"s",count:43),callbackDigest:String(repeating:"d",count:64))
        #expect(throws:ComponentAdapterError.denied) {
            try Login.record(account,client:"prefix" + pending.secret,credential:pending)
        }
        #expect(!String(reflecting:pending).contains(pending.secret))
        let response = ServiceResponse(status:200,headers:["content-type":"application/json"],
                                       body:Data(#"{"client_id":"one","client_id":"two"}"#.utf8))
        #expect(throws:Login.Failure.registration) { try Login.document(response,failure:.registration) }
    }
}
