import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct TraktCommandTests {
    private func prepare(_ command: ServiceCommand, host: String = "https://api.trakt.tv",
                         profile: String = "trakt", action: String = "update",
                         path: [String] = ["sync", "history", "remove"],
                         key: String = "client") throws -> ServicePlan {
        try command.prepare(on: ServiceEndpoint(official: host), path: path, action: action,
            headers: ["trakt-api-key": key, "trakt-api-version": "2", "Content-Type": "application/json"],
            profile: profile)
    }

    @Test(arguments: [Int64(1), 9_007_199_254_740_993, Int64.max])
    func onePositiveInt64WithoutRounding(id: Int64) throws {
        let plan = try prepare(.traktUndo(id))
        #expect(plan.method == "POST" && plan.mutating)
        #expect(plan.body == Data("{\"ids\":[\(id)]}".utf8))
        let data = try #require(plan.body)
        let decoded = try JSONDecoder().decode([String: [Int64]].self, from: data)
        #expect(decoded == ["ids": [id]])
    }

    @Test func cannotDowngradeOrRedirectUndo() throws {
        let undo = ServiceCommand.traktUndo(1)
        for action in ["read", "refresh", "create", "send", "delete"] {
            #expect(throws: ComponentAdapterError.denied) { try prepare(undo, action: action) }
        }
        for id: Int64 in [.min, -1, 0] {
            #expect(throws: ComponentAdapterError.denied) { try prepare(.traktUndo(id)) }
        }
        for host in ["https://api.trakt.tv/tenant", "https://api.trakt.tv:443",
                     "https://auth.trakt.tv", "https://api.trakt.tv.example"] {
            #expect(throws: ComponentAdapterError.denied) { try prepare(undo, host: host) }
        }
        #expect(throws: ComponentAdapterError.denied) { try prepare(undo, path: ["sync", "watchlist", "remove"]) }
        #expect(throws: ComponentAdapterError.denied) { try prepare(undo, profile: "tmdb") }
        #expect(throws: ComponentAdapterError.denied) { try prepare(undo, key: "client bad") }
        #expect(throws: ComponentAdapterError.denied) { try prepare(.get) }
        #expect(throws: ComponentAdapterError.denied) { try prepare(.post(.object(["ids": .array([.number(1)])]))) }
        #expect(throws: ComponentAdapterError.denied) { try prepare(.delete, action: "delete") }
    }

    @Test func readsAndApprovedWritesStayDistinct() throws {
        let get = try prepare(.get, action: "read", path: ["users", "settings"])
        #expect(!get.mutating && get.method == "GET")
        #expect(get.headers["content-type"] == "application/json")
        let post = ServiceCommand.post(.object([:]))
        let create = try prepare(post, action: "create", path: ["sync", "history"])
        #expect(create.mutating && create.method == "POST")
        #expect(throws: ComponentAdapterError.denied) { try prepare(post, path: ["sync", "history"]) }
        #expect(throws: ComponentAdapterError.denied) { try prepare(post, path: ["sync", "unknown"]) }
        #expect(throws: ComponentAdapterError.denied) {
            try prepare(post, profile: "foreign", path: ["sync", "ratings"])
        }
    }
}
