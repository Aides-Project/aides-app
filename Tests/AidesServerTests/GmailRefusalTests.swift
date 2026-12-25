#if DEBUG
import Foundation
import Testing
@testable import AidesServer

struct GmailRefusalTests {
    @Test func quotaDenialsStaySeparateFromInsufficientPermissions() throws {
        func issue(_ status: Int, reason: String = "", retry: String = "") -> GmailRefusal? {
            let body = Data(#"{"error":{"errors":[{"reason":"\#(reason)"}]}}"#.utf8)
            return GmailRefusal(ServiceResponse(status:status,headers:["retry-after":retry],body:body))
        }
        #expect(issue(401) == .restricted)
        #expect(issue(403,reason:"domainPolicy") == .restricted)
        #expect(issue(403,reason:"insufficientPermissions") == .restricted)
        for reason in ["dailyLimitExceeded","rateLimitExceeded","userRateLimitExceeded"] {
            #expect(issue(403,reason:reason) == .rateLimited(60))
        }
        #expect(issue(429,retry:"37") == .rateLimited(37))
        #expect(issue(429,retry:"99999999") == .rateLimited(86400))
        #expect(issue(503) == .unavailable)
        #expect(issue(404) == nil)
    }

    @Test func onlyThisGenerationWaitsAndLaterRepliesCannotShortenTheDelay() async throws {
        let gate = GmailBackoff(), first = UUID(), now = ContinuousClock.now
        await gate.record(.rateLimited(60),for:first,now:now)
        await gate.record(.rateLimited(3),for:first,now:now + .seconds(1))
        try await gate.check(UUID(),now:now)
        await #expect(throws:GmailRefusal.rateLimited(60)) {
            try await gate.check(first,now:now + .milliseconds(500))
        }
        try await gate.check(first,now:now + .seconds(60))
    }
}
#endif
