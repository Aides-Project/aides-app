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
