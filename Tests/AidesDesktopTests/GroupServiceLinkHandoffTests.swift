import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct GroupServiceLinkHandoffTests {
    @Test func privateRowOnlyOpensItsApprovedColumnAfterTheFinalSessionCheck() async throws {
        let operation = ComponentJSON.object([
            "id": .string("detail"), "connection": .string("sentry"), "availability": .array([.string("view")]),
            "resources": .array([.string("project")]), "execution": .object([
                "adapter": .string("host"), "version": .number(1), "action": .string("read"),
                "capability": .string("service"), "profile": .object(["id": .string("sentry")])])])
        let sha = String(repeating: "f", count: 40)
        let resource = "10/20/dev/example/repo/team/project/dpl_a/" + sha
        let commit = "https://github.com/example/repo/commit/" + sha
        let deployment = "https://vercel.com/team/project/dpl_a"
        let item = ComponentJSON.object(["id": .string("4"), "commit": .string(sha), "release": .string(sha),
            "link": .string("https://sentry.io/organizations/10/issues/4/"),
            "github": .string(commit), "vercel": .string(deployment), "association": .string("deployment")])
        let original = ComponentJSON.object(["source": .string("sentry"), "status": .string("ok"),
            "resource": .string(resource), "organization": .string("10"), "project": .string("20"),
            "environment": .string("dev"), "items": .array([item])])
        let approved = try #require(ServiceLinks(operation: operation, result: original, resources: [resource]))
        let visible = ComponentServiceLinks.pageOutput(original)
        let row = try #require(visible["items"]?.arrayValue?.first)
        for key in ["github", "vercel", "link", "url"] { #expect(row[key] == nil) }
        let target = try #require(approved.group?.destination(column: "github", item: row, index: 0))
        #expect(target.url.absoluteString == commit)
        #expect(approved.group?.destination(column: "vercel", item: row, index: 0)?.url.absoluteString == deployment)
        let key = UUID().uuidString
        var opened = [URL]()
        var active = true
        func confirm(_ disconnected: Bool) async throws -> Bool {
            try await ServiceLinkHandoff.confirm(target, approved: approved, approval: key, active: { active },
                authorize: { claim in
                    #expect(claim == .object(["approval": .string(key), "digest": .string(target.serviceLinkDigest)]))
                    active = !disconnected
                    return .object(["serviceLink": claim, "milliseconds": .number(5000)])
                }, open: { opened.append($0); return true })
        }
        #expect(try await !confirm(true))
        #expect(opened.isEmpty)
        active = true
        #expect(try await confirm(false))
        #expect(opened == [target.url])
    }
}
