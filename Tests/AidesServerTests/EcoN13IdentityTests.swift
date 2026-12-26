import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct EcoN13IdentityTests {
    @Test func actorIsVerifiedByStableID() throws {
        let id = UUID().uuidString
        func settings(_ ids: CJ) -> CJ {
            .object(["user": .object(["username": .string("same-name"), "ids": ids])])
        }
        #expect(try TraktIdentity.subject(settings(.object(["uuid": .string(id)]))) == id)
        for untrusted in [CJ.object(["slug": .string(id)]), .object(["uuid": .string("a/b")]), .null] {
            #expect(throws: (any Error).self) { try TraktIdentity.subject(settings(untrusted)) }
        }
        #expect(try TraktIdentity.headers("fixture")["trakt-api-version"] == "2")
        #expect(throws: (any Error).self) { try TraktIdentity.headers("bad\nheader") }
    }
}
