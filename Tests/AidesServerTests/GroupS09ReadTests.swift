import AidesCore
import Foundation
import Testing
@testable import AidesServer

actor S09Replay {
    static let root = "https://posts.example.org"
    static let resource = "mastodon.posts.example.org.101"
    static let author: CJ = .object(["id": .string("101"), "username": .string("kai"), "acct": .string("kai")])
    let generation = UUID()
    var queue: [ServiceResponse]
    var plans: [ServicePlan] = []
    var targets: [String] = []
    init(_ queue: [ServiceResponse] = []) { self.queue = queue }

    static func response(_ body: CJ, code: Int = 200, link: String? = nil) throws -> ServiceResponse {
        ServiceResponse(status: code, headers: link.map { ["link": $0] } ?? [:], body: try JSONEncoder().encode(body))
    }

    static func row(_ overrides: [String: CJ] = [:]) -> CJ {
        let fields: [String: CJ] = ["id": .string("856"), "created_at": .string("2026-12-22T03:01:01.230Z"),
            "quote_approval": .object(["automatic": .array([]), "manual": .array([]), "current_user": .string("automatic")]),
            "visibility": .string("private"), "language": .string("en"), "spoiler_text": .string(""),
            "sensitive": .bool(false), "bookmarked": .bool(false), "account": author,
            "content": .string("<p>News &amp; views<img src='https://tracker.example/'></p>"),
            "url": .string(root + "/@kai/856"), "mentions": .array([])]
        return .object(fields.merging(overrides) { _, new in new })
    }

    nonisolated func client(_ operation: String, _ extra: [String: CJ] = [:],
                            timeline: Bool = true) throws -> MastodonAPI {
        let endpoint = try ServiceEndpoint(official: Self.root)
        var scopes: Set<String> = ["profile", "bookmarks", "save", "publish"]
        if timeline { scopes.insert("timeline") }
        let access = try MastodonAccess(endpoint: endpoint, subject: "posts.example.org:101",
            generation: generation, binding: "area", scopes: scopes, operation: operation,
            selector: Self.resource, input: .object(extra.merging(["resource": .string(Self.resource)]) { _, n in n }))
        let action = MastodonAccess.routes.first(where: { $0.operation == operation })!.action
        return MastodonAPI(access: access) { command, path, query, headers in
            let plan = try command.prepare(on: endpoint, path: path, action: action, headers: headers, profile: "mastodon")
            let target = try endpoint.url(segments: path, query: query)
            return try await self.consume(plan, target.absoluteString)
        }
    }

    func consume(_ plan: ServicePlan, _ url: String) throws -> ServiceResponse {
        targets.append(url)
        plans.append(plan)
        guard !queue.isEmpty else { throw ServiceTransportError.timeout }
        return queue.removeFirst()
    }
}

struct GroupS09ReadTests {
    typealias R = S09Replay

    @Test func nextFollowsOnlyReviewedLinks() async throws {
        for (operation, route) in [("home", "timelines/home"), ("bookmarks", "bookmarks")] {
            let path = R.root + "/api/v1/" + route
            let first = try R.response(.array([]), link: "<\(path)?max_id=55&limit=20>; rel=\"next\"")
            let second = try R.response(.array([R.row()]))
            let server = R([try R.response(R.author), first, second])
            let api = try server.client(operation, ["page": .string("2"), "query": .string("news"),
                "author": .string("Kai")], timeline: operation == "home")
            #expect(try await api.verifyActor() == "kai")
            let item = try await api.list()["items"]?.list.first
            #expect(item?["body"] == .string("News & views"))
            #expect(item?["link"] == .string(R.root + "/@kai/856"))
            #expect(item?["visibility"] == .string("private"))
            #expect(await server.targets.suffix(2) == [path + "?limit=20", path + "?max_id=55&limit=20"])
            for href in ["https://other.example/api/v1/" + route + "?max_id=8", "/api/v2/instance?max_id=6",
                         "?max_id=7&limit=40", "?max_id=4&token=secret", "?max_id=9&max_id=7", "?max_id=0"] {
                let bad = R([try R.response(.array([]), link: "<\(href)>; rel=\"next\"")])
                await #expect(throws: ServiceTransportError.self) {
                    try await bad.client(operation, ["page": .string("2")]).list()
                }
                #expect(await bad.targets.count == 1)
            }
        }
    }

    @Test func protectedContentAndDeletion() async throws {
        let sensitive = R.row(["spoiler_text": .string("CW"), "url": .string("https://other.example/@kai/856")])
        let hidden = R.row(["id": .string("889"), "filtered": .array([.object([:])])])
        let server = R([try R.response(.array([sensitive, hidden])), try R.response(.array([sensitive])),
                        try R.response(sensitive), try R.response(.null, code: 404)])
        let visible = try await server.client("home").list()
        #expect(visible["items"]?.list.count == 1)
        #expect(visible["items"]?.list.first?["body"] == .string(""))
        #expect(visible["items"]?.list.first?["warning"] == .string("CW"))
        #expect(visible["items"]?.list.first?["link"] == .string(R.root + "/@kai/856"))
        let search = try await server.client("home", ["query": .string("News")]).list()
        #expect(search["status"] == .string("empty"))
        let detail = try server.client("detail", ["id": .string("856")])
        let opened = try await detail.selected(beforeWrite: { throw ComponentAdapterError.denied })
        #expect(opened["items"]?.list.first?["body"] == .string("News & views"))
        let deleted = try await detail.selected(beforeWrite: { throw ComponentAdapterError.denied })
        #expect(deleted["status"] == .string("removed"))
        #expect(deleted["items"] == .array([]))
    }

    @Test func boostRespectsBothLayersBeforeFiltering() async throws {
        for (outer, inner, sensitive) in [("", "", true), ("Outside", "", false),
                                          ("Outside", "Inside", true), ("", "Inside", false)] {
            let original = R.row(["spoiler_text": .string(inner)])
            let boost = R.row(["id": .string("2000"), "reblog": original,
                               "sensitive": .bool(sensitive), "spoiler_text": .string(outer)])
            let response = try R.response(.array([boost]))
            let server = R([response, response])
            let rows = try await server.client("home").list()
            let item = try #require(rows["items"]?.list.first)
            #expect(item["body"] == .string(""))
            #expect(item["sensitive"] == .bool(sensitive))
            let warning = [outer, inner].filter { !$0.isEmpty }.joined(separator: "\n")
            #expect(item["warning"] == .string(warning))
            let filtered = try await server.client("bookmarks", ["query": .string("views")]).list()
            #expect(filtered["items"] == .array([]))
        }
    }

    @Test func bookmarkChecksCurrentAndReadback() async throws {
        for operation in ["bookmark", "unbookmark"] {
            let initial = R.row(["bookmarked": .bool(operation != "bookmark")])
            let changed = R.row(["bookmarked": .bool(operation == "bookmark")])
            let server = R(try [initial, changed, changed, .null, changed].map { try R.response($0, code: $0 == .null ? 404 : 200) })
            let row = try #require(try MastodonStatus(initial, access: server.client(operation).access))
            let params: [String: CJ] = ["id": .string("856"), "version": .string(row.version), "author": .string("@kai")]
            let api = try server.client(operation, params)
            let result = try await api.selected(beforeWrite: {})
            #expect(result["items"]?.list.first?["bookmarked"] == .bool(operation == "bookmark"))
            await #expect(throws: ComponentAdapterError.conflict) { try await api.selected(beforeWrite: {}) }
            await #expect(throws: ComponentAdapterError.conflict) { try await api.selected(beforeWrite: {}) }
            #expect(await server.plans.map(\.method) == ["GET", "POST", "GET", "GET", "GET"])
            #expect(await server.targets[1] == R.root + "/api/v1/statuses/856/" + operation)
        }
    }
}
