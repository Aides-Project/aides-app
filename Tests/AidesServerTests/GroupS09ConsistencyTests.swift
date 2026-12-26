import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS09ConsistencyTests {
    typealias R = S09Replay
    typealias P = GroupS09PublishTests

    @Test func lostReplyConsumesOtherDevicesEquivalentTicket() async throws {
        let reviews = MastodonReviews()
        let site = try R.response(P.instance())
        let server = R([site, site, site, try R.response(.null, code: 500), site, site])
        let client = try server.client("preview", P.base)
        func create() async throws -> MastodonAPI {
            let output = try await client.publish(actor: "kai", reviews: reviews, beforeWrite: {})
            var post = P.base
            post["review"] = output["items"]?.list.first?["review"]
            post["mentions"] = .string("none")
            return try server.client("post", post)
        }
        let first = try await create()
        let second = try await create()
        #expect(first.access.input["review"] != second.access.input["review"])
        await #expect(throws: ComponentAdapterError.unknown) {
            try await first.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        for duplicate in [first, second] {
            await #expect(throws: ComponentAdapterError.conflict) {
                try await duplicate.publish(actor: "kai", reviews: reviews, beforeWrite: {})
            }
        }
        #expect(await server.plans.filter(\.mutating).count == 1)
    }

    @Test func independentDraftAndConnectionRemainUsable() async throws {
        let reviews = MastodonReviews()
        let a = R(), b = R()
        func preview(_ server: R, _ input: [String: CJ]) throws -> MastodonPreview {
            try MastodonPreview(MastodonDraft(.object(input)), access: server.client("preview", input).access,
                                actor: "kai", instance: P.instance())
        }
        let original = try preview(a, P.base)
        let another = try preview(a, P.base.merging(["body": .string("Different")]) { _, new in new })
        let independent = try preview(b, P.base)
        let otherDraft = try await reviews.create(another)
        let otherAccount = try await reviews.create(independent)
        var tickets: [String] = []
        for _ in 0..<8 { tickets.append(try await reviews.create(original)) }
        let wins = await withTaskGroup(of: Int.self) { group in
            for ticket in tickets {
                group.addTask {
                    do { try await reviews.consume(ticket, preview: original); return 1 }
                    catch { return 0 }
                }
            }
            var count = 0
            for await value in group { count += value }
            return count
        }
        #expect(wins == 1)
        try await reviews.consume(otherDraft, preview: another)
        try await reviews.consume(otherAccount, preview: independent)
        let renewed = try await reviews.create(original)
        try await reviews.consume(renewed, preview: original)
    }
}

extension GroupS09ConsistencyTests {
    private func publish(_ version: String, post: CJ, read: CJ, modern: Bool) async throws -> String {
        let site = P.instance(version)
        let source = CJ.object(["id": .string("856"), "text": .string("News & views"), "spoiler_text": .string("")])
        let server = R(try [site, site, post, read, source].map { try R.response($0) })
        let reviews = MastodonReviews()
        var input = P.base
        input["visibility"] = .string("public")
        let preview = try await server.client("preview", input).publish(actor: "kai", reviews: reviews, beforeWrite: {})
        input["review"] = preview["items"]?.list.first?["review"]
        input["mentions"] = .string("none")
        let api = try server.client("post", input)
        let result: String
        do {
            let output = try await api.publish(actor: "kai", reviews: reviews, beforeWrite: {})
            result = try #require(output["items"]?.list.first?["readback"]?.stringValue)
        } catch ComponentAdapterError.unknown {
            result = "unknown"
        }
        let writes = await server.plans.filter(\.mutating)
        #expect(writes.count == 1)
        let payload = try JSONDecoder().decode(CJ.self, from: #require(writes.first?.body))
        #expect(payload["quote_approval_policy"] == (modern ? .string("nobody") : nil))
        return result
    }

    @Test func quotePolicyMustExcludeAllOtherAudiences() async throws {
        let approved = R.row(["visibility": .string("public")])
        let verified = try await publish("4.5.0", post: approved, read: approved, modern: true)
        #expect(verified == "verified")
        for scope in ["public", "followers", "following", "unsupported_policy", "new_scope"] {
            let unexpected = R.row(["visibility": .string("public"), "quote_approval": .object([
                "automatic": .array([.string(scope)]), "manual": .array([]), "current_user": .string("automatic")
            ])])
            let changed = try await publish("4.5.1", post: approved, read: unexpected, modern: true)
            #expect(changed == "unknown")
            let both = try await publish("5.0.0", post: unexpected, read: unexpected, modern: true)
            #expect(both == "unknown")
        }
        let manual = R.row(["visibility": .string("public"), "quote_approval": .object([
            "automatic": .array([]), "manual": .array([.string("public")])
        ])])
        let result = try await publish("4.5.0", post: manual, read: approved, modern: true)
        #expect(result == "unknown")
    }

    @Test func quotePolicyPresenceFollowsInstanceVersion() async throws {
        var fields = try #require(R.row(["visibility": .string("public")]).objectValue)
        fields["quote_approval"] = nil
        let legacy = CJ.object(fields)
        for version in ["4.3.0", "4.4.4"] {
            let verified = try await publish(version, post: legacy, read: legacy, modern: false)
            #expect(verified == "verified")
        }
        let result = try await publish("4.5.0", post: legacy, read: legacy, modern: true)
        #expect(result == "unknown")
        let malformed = R.row(["visibility": .string("public"), "quote_approval": .object(["manual": .array([])])])
        let rejected = try await publish("4.5.0", post: malformed, read: malformed, modern: true)
        #expect(rejected == "unknown")
    }
}
