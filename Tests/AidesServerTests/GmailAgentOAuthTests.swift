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
        #expect(!provider.scopes.contains("mail.cloud"))
        let read: Set<String> = ["mail.agent","mail.list","mail.local"]
        let base = "https://www.googleapis.com/auth/gmail.messages."
        #expect(try GmailAgentOAuth.requested(read) == ["openid",base+"readonly"])
        #expect(try GmailAgentOAuth.requested(read.union(["mail.trash"])) == ["openid",base+"readonly",base+"delete"])
        #expect(try GmailAgentOAuth.requested(read.union(["mail.organize"])) ==
            ["openid",base+"readonly",base+"modify",base+"delete"])
        for invalid in [read.subtracting(["mail.agent"]),read.subtracting(["mail.local"]),
                        read.union(["mail.cloud"]),read.subtracting(["mail.local"]).union(["mail.cloud"]),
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

    @Test func partialApprovals() throws {
        let base = "https://www.googleapis.com/auth/"
        let read = ["openid",base + "gmail.messages.readonly"]
        let local: Set<String> = ["mail.agent","mail.list","mail.local","mail.body"]
        #expect(GmailAgentOAuth.offered(["openid"]).isEmpty)
        #expect(GmailAgentOAuth.offered(Set(read)) == local)
        let write = Set(read + [base + "gmail.send",base + "userinfo.email"])
        #expect(GmailAgentOAuth.offered(write) == local)
        let draft = write.union([base + "gmail.drafts"])
        #expect(GmailAgentOAuth.offered(draft) == local.union(["mail.send","mail.draft"]))
        let broad = draft.union([base + "gmail.modify"])
        #expect(GmailAgentOAuth.offered(broad) == local.union(["mail.send","mail.draft","mail.forward","mail.attachment"]))
        var review = try Self.review()
        review.ceiling = Set(read)
        #expect(try GmailAgentOAuth.profile(review).scopes == local)
        let expired = review.firstObtained.addingTimeInterval(30 * 86400)
        GmailAgentReview.$installed.withValue(review) {
            #expect(GmailAgentReview.available())
            #expect(Set(GmailAgentService.routes.map(\.operation)) == ["find","extract"])
            #expect(!GmailAgentReview.available(now:expired))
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

    @Test func controlledProject() throws {
        let valid = try Self.review()
        let checks: Set<TrustedOAuth.Check> = [.publicClient,.identity,.refresh,.revocation,.distribution,.loopbackPKCE,
                                               .standardTier,.verifiedDeletion,.regionalAccess,.adminAccess,
                                               .limitedUse,.agentClient,.mcpAPI]
        func candidate(_ flags: Set<TrustedOAuth.Check>, age: TimeInterval = 0,
                       limit: Int = 100, wrongService: Bool = false) -> GmailAgentReview? {
            let review = TrustedOAuth.Review(environment:.testing,service:wrongService ? .gmail : .gmailagent,
                reference:"gmailagent.testing.1",checks:flags,scopes:["openid","https://www.googleapis.com/auth/gmail.messages.readonly"])
            return GmailAgentReview.review(.init(review:review,clientID:valid.clientID,
                agent:.init(firstObtained:Date.now.addingTimeInterval(-age),pins:valid.pins,
                            dailyLimit:limit,standardTier:true,verifiedDeletion:true)))
        }
        #expect(candidate(checks)?.quota.limit == 100)
        for check in checks { #expect(candidate(checks.subtracting([check])) == nil) }
        #expect(candidate(checks,wrongService:true) == nil)
        #expect(candidate(checks,limit:5001) == nil)
        #expect(candidate(checks,limit:0) == nil)
        #expect(candidate(checks,age:30*86400) == nil)
        #expect(candidate(checks,age:-300) == nil)
        #expect(GmailAgentReview.installed == nil)
    }

    @Test func compositeQuotaAndMinuteWindow() async throws {
        let daily = GmailProjectQuota(limit:11), start = ContinuousClock.now
        try await daily.reserve(tool:"search_threads",now:start)
        try await daily.reserve(tool:"send_message",now:start)
        await #expect(throws:GmailMCPError.rateLimited(nil)) {
            try await daily.reserve(now:start + .seconds(86399))
        }
        let minute = GmailProjectQuota(limit:5000,perMinute:700)
        try await minute.reserve(tool:"search_threads",now:start)
        await #expect(throws:GmailMCPError.rateLimited(nil)) {
            try await minute.reserve(tool:"create_draft",now:start + .seconds(59))
        }
        for name in ["forward","reply","get_message","get_draft","trash_message","untrash_message",
                     "send_message","create_draft","update_message_labels"] {
            try await minute.reserve(tool:name,now:start + .seconds(60))
        }
        await #expect(throws:GmailMCPError.rateLimited(nil)) {
            try await minute.reserve(tool:"reply",now:start + .seconds(61))
        }
    }
}
