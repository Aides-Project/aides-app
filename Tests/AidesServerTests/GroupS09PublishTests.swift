import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS09PublishTests {
    typealias R = S09Replay
    static let base: [String: CJ] = ["body": .string("News & views"), "visibility": .string("private"),
                                    "language": .string("en"), "authorship": .string("self")]

    static func instance(_ version: String = "4.5.0", size: Int = 500) -> CJ {
        .object(["domain": .string("posts.example.org"), "version": .string(version),
                 "rules": .array([.object(["text": .string("Be civil.")])]),
                 "configuration": .object(["statuses": .object(["max_characters": .int(size),
                                                                 "characters_reserved_per_url": .int(23)])])])
    }

    @Test func draftConstraints() throws {
        let access = try R().client("preview").access
        func draft(_ extra: [String: CJ]) throws -> MastodonDraft {
            try MastodonDraft(.object(Self.base.merging(extra) { _, v in v }))
        }
        for invalid: [String: CJ] in [
            ["language": .string("zz")], ["visibility": .string("direct")], ["visibility": .string("everyone")],
            ["body": .string("@reveal@other.example@example.org")], ["authorship": .string("assisted")],
            ["body": .string("hello\u{202e}@user")], ["warning": .string("@new")],
            ["body": .string("https://posts.example.org/?q=@hidden")], ["body": .string("@name@8.8.8.8")]
        ] {
            #expect(throws: (any Error).self) { try draft(invalid) }
        }
        let direct = try draft(["body": .string("@kai @sam@elsewhere.example #AI"),
                                "visibility": .string("direct"), "authorship": .string("assisted")])
        #expect(direct.mentions == "@kai @sam@elsewhere.example")
        let permalink = try draft(["body": .string("Read https://posts.example.org/@name/734 @kai@users.example.org.")])
        #expect(permalink.mentions == "@kai@users.example.org")
        let url = try draft(["body": .string("https://abc.io"), "warning": .string("CW")])
        #expect(url.count(reserved: 23) == 25)
        #expect(throws: ComponentAdapterError.limit) {
            try MastodonPreview(url, access: access, actor: "kai", instance: Self.instance(size: 24))
        }
        #expect(throws: ComponentAdapterError.denied) {
            try MastodonPreview(url, access: access, actor: "kai", instance: Self.instance("4.2.9"))
        }
    }

    @Test func confirmationAndReceipt() async throws {
        for timeline in [false, true] {
            let site = Self.instance()
            let source = CJ.object(["id": .string("856"), "text": .string("News & views"), "spoiler_text": .string("")])
            let server = R(try [R.author, site, R.author, site, R.row(), R.row(), source].map { try R.response($0) })
            let preview = try await GroupS09.run(server.client("preview", Self.base, timeline: timeline)) {
                throw ComponentAdapterError.denied
            }
            let summary = try #require(preview["items"]?.list.first)
            #expect(summary["rules"] == .string("Be civil."))
            #expect(summary["mentions"] == .string("none"))
            var inputs = Self.base
            inputs["review"] = summary["review"]
            inputs["mentions"] = summary["mentions"]
            let api = try server.client("post", inputs, timeline: timeline)
            let result = try await GroupS09.run(api) {}
            let row = try #require(result["items"]?.list.first)
            #expect(row["readback"] == .string(timeline ? "verified" : "notAuthorized"))
            #expect(row["body"] == nil)
            #expect(await server.targets.count == (timeline ? 7 : 5))
            if timeline {
                #expect(await server.targets.last == R.root + "/api/v1/statuses/856/source")
            }
            let plans = await server.plans
            #expect(plans.filter(\.mutating).count == 1)
            #expect(plans[4].headers["idempotency-key"] == inputs["review"]?.text)
            let payload = try JSONDecoder().decode(CJ.self, from: #require(plans[4].body))
            #expect(payload["visibility"] == .string("private"))
            #expect(payload["status"] == Self.base["body"])
            #expect(payload["quote_approval_policy"] == .string("nobody"))
            var receipt: [String: CJ] = ["operation": .string("post"), "source": .string("view"), "status": .string("ok")]
            GroupS09.stamp(&receipt, entry: "mastodon", input: api.access.input, result: result)
            #expect(receipt["mastodonStatus"] == .string("856"))
            #expect(receipt["mastodonLink"] == .string(R.root + "/@kai/856"))
            #expect(receipt["mastodonSubmission"] == summary["review"])
            #expect(receipt.count == 6)
        }
    }

    @Test func identicalRemotePostsMustMatchApprovedSource() async throws {
        let site = Self.instance()
        let wrong = R.row(["content": .string("<p>Not the approved text</p>")])
        let source: [String: CJ] = ["id": .string("856"), "text": .string("News & views"), "spoiler_text": .string("")]
        for (key, value) in [("text", "Not the approved text"), ("id", "857"), ("spoiler_text", "Unexpected")] {
            let mismatch = CJ.object(source.merging([key: .string(value)]) { _, new in new })
            let server = R(try [R.author, site, R.author, site, wrong, wrong, mismatch].map { try R.response($0) })
            let preview = try await GroupS09.run(server.client("preview", Self.base)) {}
            var inputs = Self.base
            inputs["review"] = preview["items"]?.list.first?["review"]
            inputs["mentions"] = .string("none")
            let api = try server.client("post", inputs)
            await #expect(throws: ComponentAdapterError.unknown) { try await GroupS09.run(api) {} }
            #expect(await server.plans.filter(\.mutating).count == 1)
        }
    }

    @Test func missingSourceDoesNotConfirmOrResend() async throws {
        let site = Self.instance()
        let server = R(try [R.author, site, R.author, site, R.row(), R.row()].map { try R.response($0) })
        let preview = try await GroupS09.run(server.client("preview", Self.base)) {}
        var inputs = Self.base
        inputs["review"] = preview["items"]?.list.first?["review"]
        inputs["mentions"] = .string("none")
        let receipt = try await GroupS09.run(server.client("post", inputs)) {}
        #expect(receipt["items"]?.list.first?["readback"] == .string("unavailable"))
        #expect(await server.plans.filter(\.mutating).count == 1)
    }

    @Test func changesDowngradeDenialAndLoss() async throws {
        let site = Self.instance()
        let server = R(try Array(repeating: site, count: 5).map { try R.response($0) })
        let reviews = MastodonReviews()
        let preview = try await server.client("preview", Self.base).publish(actor: "kai", reviews: reviews, beforeWrite: {})
        let summary = try #require(preview["items"]?.list.first)
        var post = Self.base
        post["review"] = summary["review"]
        post["mentions"] = summary["mentions"]
        var wider = post
        wider["visibility"] = .string("public")
        let first = try server.client("post", wider)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await first.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        var mention = post
        mention["body"] = .string("@extra News & views")
        let second = try server.client("post", mention)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await second.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        let api = try server.client("post", post)
        await #expect(throws: ComponentAdapterError.denied) {
            try await api.publish(actor: "kai", reviews: reviews, beforeWrite: { throw ComponentAdapterError.denied })
        }
        #expect(await server.plans.allSatisfy { !$0.mutating })
        await #expect(throws: ComponentAdapterError.unknown) {
            try await api.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        let digest = try MastodonPreview(MastodonDraft(.object(post)), access: api.access, actor: "kai", instance: site)
        let token = try #require(post["review"]?.text)
        await #expect(throws: ComponentAdapterError.conflict) { try await reviews.consume(token, preview: digest) }
        let expired = try await reviews.create(digest, now: Date.now.addingTimeInterval(-3601))
        await #expect(throws: ComponentAdapterError.conflict) { try await reviews.consume(expired, preview: digest) }
        #expect(await server.plans.filter(\.mutating).count == 1)
    }

    @Test func publishingStopsOnNewRulesOrAudienceMismatch() async throws {
        let original = Self.instance()
        let changed = Self.instance(size: 400)
        let wrong = R.row(["visibility": .string("public")])
        let server = R(try [original, changed, original, wrong].map { try R.response($0) })
        let reviews = MastodonReviews()
        let preview = try await server.client("preview", Self.base).publish(actor: "kai", reviews: reviews, beforeWrite: {})
        var input = Self.base
        input["review"] = preview["items"]?.list.first?["review"]
        input["mentions"] = .string("none")
        let api = try server.client("post", input)
        await #expect(throws: ComponentAdapterError.conflict) {
            try await api.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        #expect(await server.plans.allSatisfy { !$0.mutating })
        await #expect(throws: ComponentAdapterError.unknown) {
            try await api.publish(actor: "kai", reviews: reviews, beforeWrite: {})
        }
        #expect(await server.plans.filter(\.mutating).count == 1)
    }

    @Test func concurrencyAndAccountRevocation() async throws {
        let preview = try MastodonPreview(MastodonDraft(.object(Self.base)), access: R().client("preview").access,
                                          actor: "kai", instance: Self.instance())
        let reviews = MastodonReviews()
        let token = try await reviews.create(preview)
        let wins = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    do { try await reviews.consume(token, preview: preview); return 1 }
                    catch { return 0 }
                }
            }
            var count = 0
            for await value in group { count += value }
            return count
        }
        #expect(wins == 1)
        let server = R([try R.response(.null, code: 403), try R.response(.null, code: 429),
                        try R.response(R.author), try R.response(.array([]))])
        let api = try server.client("home")
        await #expect(throws: ComponentAdapterError.denied) { try await GroupS09.run(api) {} }
        #expect(try await GroupS09.run(api) {}["status"] == .string("rateLimited"))
        #expect(try await GroupS09.run(api) {}["status"] == .string("empty"))
        #expect(try await GroupS09.run(api) {}["status"] == .string("offline"))
    }
}
