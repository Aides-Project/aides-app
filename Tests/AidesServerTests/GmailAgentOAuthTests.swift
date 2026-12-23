import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GmailAgentOAuthTests {
    static func review(standard: Bool = true, deletion: Bool = true, age: TimeInterval = 0) throws -> GmailAgentReview {
        let pins = try Dictionary(uniqueKeysWithValues:GmailAgentReview.tools.map { name in
            let item: CJ = .object(["name":.string(name),"inputSchema":.object(["type":.string("object")])])
            return (name,try ComponentAdapterHost.digest(JSONEncoder.sortedComponent(item)))
        })
        return .init(clientID:"123-synthetic.apps.googleusercontent.com",
            firstObtained:Date.now.addingTimeInterval(-age),pins:pins,quota:GmailProjectQuota(limit:100),
            standardTier:standard,verifiedDeletion:deletion)
    }

    @Test func registration() throws {
        #expect(OAuthProvider.installed.allSatisfy { $0.id != "gmailagent" })
        for candidate in try [nil, Self.review(standard:false), Self.review(deletion:false),
                              Self.review(age:30*86400), Self.review(age:-600)] {
            #expect(throws:ComponentAdapterError.unavailable) { try GmailAgentOAuth.profile(candidate) }
        }
        let provider = try GmailAgentOAuth.profile(Self.review())
        #expect(provider.id == "gmailagent")
        let read: Set<String> = ["mail.agent","mail.list","mail.local"]
        let base = "https://www.googleapis.com/auth/gmail.messages."
        #expect(try GmailAgentOAuth.requested(read) == ["openid",base+"readonly"])
        #expect(try GmailAgentOAuth.requested(read.union(["mail.trash"])) == ["openid",base+"readonly",base+"delete"])
        #expect(try GmailAgentOAuth.requested(read.union(["mail.organize"])) ==
            ["openid",base+"readonly",base+"modify",base+"delete"])
        for invalid in [read.subtracting(["mail.agent"]),read.subtracting(["mail.local"]),
                        read.union(["mail.send"]), read.union(["mail.forward"])] {
            #expect(throws:ComponentAdapterError.denied) { try GmailAgentOAuth.requested(invalid) }
        }
        let draft = read.union(["mail.draft"]), send = draft.union(["mail.send"])
        let forwardGrant = send.union(["mail.body","mail.forward","mail.attachment"])
        let auth = "https://www.googleapis.com/auth/"
        #expect(try GmailAgentOAuth.requested(draft) ==
            ["openid",base+"readonly",auth+"userinfo.email",auth+"gmail.drafts"])
        #expect(try GmailAgentOAuth.requested(send) ==
            ["openid",base+"readonly",auth+"userinfo.email",auth+"gmail.drafts",auth+"gmail.send"])
        #expect(try GmailAgentOAuth.requested(forwardGrant) == ["openid",auth+"userinfo.email",auth+"gmail.modify"])
        for key in ["mail.send","mail.body","mail.draft","mail.attachment","mail.forward"] {
            #expect(throws:ComponentAdapterError.denied) { try GmailAgentOAuth.requested(forwardGrant.subtracting([key])) }
        }
        #expect(throws:ComponentAdapterError.denied) {
            try GmailAgentOAuth.address(.object(["email":.string("test@example.invalid"),"email_verified":.bool(false)]))
        }
        let forward = GmailMCPCommand.forward(id:"m",mail:.init(to:[],cc:[],bcc:[],subject:"",body:""))
        #expect(throws:ComponentAdapterError.denied) {
            try forward.authorize(operation:"send",action:"send",scopes:["mail.agent","mail.send"])
        }
    }

    @Test func rollingLimit() async throws {
        let quota = GmailProjectQuota(limit:2), start = ContinuousClock.now
        try await quota.reserve(now:start)
        await quota.throttle(19,now:start)
        await #expect(throws:GmailMCPError.rateLimited(nil)) { try await quota.reserve(now:start + .seconds(18)) }
        try await quota.reserve(now:start + .seconds(19))
        await #expect(throws:GmailMCPError.rateLimited(nil)) { try await quota.reserve(now:start + .seconds(86399)) }
        try await quota.reserve(now:start + .seconds(86400))
        #expect(await quota.throttles == 1)
    }
}
