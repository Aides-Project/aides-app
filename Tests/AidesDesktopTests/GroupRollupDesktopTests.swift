import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

@MainActor
struct GroupRollupDesktopTests {
    typealias JSON = ComponentJSON

    @Test func chooseOnlyLiveExplicitResources() async throws {
        let area = UUID()
        let installation = UUID().uuidString
        let op = JSON.object(["id": .string("report"), "availability": .array([.string("view")])])
        let definition = JSON.object(["operations": .array([op]),
                                       "purposeUses": .object(["report": .array([.string("display")])])])
        let item = JSON.object(["id": .string(installation), "manifest": .object(["id": .string("website-analytics")]),
                                "connectors": .object(["ga4": definition, "searchconsole": definition])])
        var bindings = [JSON]()
        var accounts = [JSON]()
        let enabled = ["primary", "other-account", "search"]
        for name in enabled + ["revoked", "old", "project", "wrong-area", "wrong-install", "agent", "removed"] {
            let source = name == "search" ? "searchconsole" : name == "agent" ? "ga4agent" : "ga4"
            var page = JSON.object([
                "id": .string(name), "entry": .string(source), "kind": .string("view"),
                "area": .string(name == "wrong-area" ? UUID().uuidString : area.uuidString),
                "installation": .string(name == "wrong-install" ? "other" : installation),
                "enabled": .bool(name != "removed"), "version": .number(2), "connector": .string("link-" + name),
                "connectorVersion": .number(name == "old" ? 1 : 2)
            ])
            if name == "project" { page = page.updating("projects", .array([.string(UUID().uuidString)])) }
            if name == "search" {
                page = page.updating("configuration", .object(["resource": .string("site")]))
            }
            let resources = name == "search" ? ["site", "not-configured"] : ["1/2"]
            var connector = page.updating("kind", .string("connector")).updating("id", .string("link-" + name))
                .updating("operations", .array([.string("report")])).updating("connection", .string(name))
                .updating("resources", .array(resources.map(JSON.string)))
            if name == "revoked" { connector = connector.updating("resourcePurposes", .object([:])) }
            bindings += [page, connector]
            accounts.append(.object(["id": .string(name), "name": .string("Same"), "entry": .string(source),
                                     "installation": .string(installation)]))
        }
        let catalog = JSON.object(["revision": .number(1), "installations": .array([item]),
                                   "bindings": .array(bindings), "connections": .array(accounts)])
        let client = ComponentClient(area: area) { body in
            #expect(body["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh()
        let choices = AnalyticsChoice.candidates(client, item: item)
        #expect(Set(choices.map { $0.page.fieldID }) == Set(enabled))
        #expect(Set(choices.map(\.id)).count == enabled.count)
        #expect(choices.filter { $0.source == "searchconsole" }.map(\.resource) == ["site"])
        for choice in choices {
            #expect(choice.selection["binding"] == choice.page["id"] && choice.selection["version"] == .number(2))
            #expect(choice.selection["connection"] == nil)
        }
        client.invalidate()
        #expect(AnalyticsChoice.candidates(client, item: item).isEmpty)
    }

    @Test func partialResultsExplainGaps() {
        for status in ["partial", "empty", "denied", "offline", "rateLimited", "invalid", "unavailable"] {
            #expect(AnalyticsComparisonResult.notice(.object(["status": .string(status)]))?.isEmpty == false)
        }
        #expect(AnalyticsComparisonResult.notice(.object(["status": .string("ok")])) == nil)
    }
}
