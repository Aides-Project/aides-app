import AidesCore
import Testing
@testable import AidesServer

struct EcoTraktLinkChannelTests {
    @Test func appLinkRequiresReviewAndExplicitClientSupport() throws {
        let fields: [String:CJ] = ["entry":.string("trakt"), "origin":.string("https://api.trakt.tv"),
                                   "declaration":.string("trakt"), "appLink":.bool(true)]
        #expect(!TraktAppLink.isEnabled)
        #expect(throws: (any Error).self) { try OAuthCoordinator.usesAppLink(.object(fields)) }
        #if DEBUG
        try TraktAppLink.$fixtureClientID.withValue("fixture") { () throws -> Void in
            #expect(try OAuthCoordinator.usesAppLink(.object(fields)))
            let invalid: [(String,CJ?)] = [
                ("entry", .string("todoist")), ("appLink", nil), ("appLink", .bool(false)),
                ("appLink", .string("true")), ("port", .int(4321)), ("deviceFlow", .bool(true)),
                ("declaration", .string("other")), ("origin", .string("https://other.example"))
            ]
            for (name,value) in invalid {
                var attempt = fields
                attempt[name] = value
                #expect(throws: (any Error).self) { try OAuthCoordinator.usesAppLink(.object(attempt)) }
            }
            #expect(try !OAuthCoordinator.usesAppLink(.object(["entry":.string("other")])))
        }
        #endif
    }
}
