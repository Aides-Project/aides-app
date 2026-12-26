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
