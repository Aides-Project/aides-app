import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS09AccessTests {
    @Test func explicitProfileAndInstance() throws {
        let endpoint = try ServiceEndpoint(official: "https://posts.example.org")
        let selected = "mastodon.posts.example.org.101"
        func access(_ scopes: Set<String>, _ owner: String = "posts.example.org:101",
                    _ operation: String = "bookmarks") throws -> MastodonAccess {
            try MastodonAccess(endpoint: endpoint, subject: owner, generation: UUID(), binding: "test", scopes: scopes,
                operation: operation, selector: selected, input: .object(["resource": .string(selected)]))
        }
        let approved = try access(["profile", "bookmarks"])
        #expect(!approved.canRead)
        #expect(throws: ComponentAdapterError.denied) { try access(["profile", "bookmarks"], "second.example.org:101") }
        #expect(throws: ComponentAdapterError.denied) { try access(["profile", "bookmarks"], "posts.example.org:102") }
        #expect(throws: ComponentAdapterError.denied) { try access(["profile", "timeline"]) }
        #expect(throws: ComponentAdapterError.denied) { try access(["bookmarks"]) }
        #expect(throws: ComponentAdapterError.denied) { try access(["profile", "bookmarks", "write"]) }
        #expect(throws: ComponentAdapterError.denied) { try access(["profile", "timeline"], "posts.example.org:101", "post") }
        for route in MastodonAccess.routes {
            #expect(route.callers == ["view"])
            #expect(route.uses == [.display])
            #expect(route.scopes.contains("profile"))
            #expect(throws: ComponentAdapterError.denied) { try route.requirePurposes(nil) }
        }
    }
}
