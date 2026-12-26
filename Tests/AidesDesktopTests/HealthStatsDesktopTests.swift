import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

@MainActor
struct HealthStatsDesktopTests {
    typealias JSON = ComponentJSON

    @Test func explicitSourceOnlyAndExpiredReply() async throws {
        let area = UUID()
        let installation = UUID().uuidString
        let ops = ["sleep","training"]
        let declaration: JSON = .object([
            "operations": .array(ops.map { .object(["id": .string($0)]) }),
            "purposeUses": .object(["sleep": .array([.string("display")]), "training": .array([.string("display")])])
        ])
        let item: JSON = .object(["id": .string(installation), "generation": .string(UUID().uuidString),
                                  "manifest": .object(["id": .string("health")]),
                                  "connectors": .object(["polar": declaration])])
        var pages = [JSON]()
        var accounts = [JSON]()
        for name in ["one","two","withdrawn","missing","wrongArea","stale"] {
            let page: JSON = .object([
                "id": .string(name), "entry": .string("polar"), "installation": .string(installation),
                "area": .string(name == "wrongArea" ? UUID().uuidString : area.uuidString),
                "kind": .string("view"), "version": .number(1), "enabled": .bool(true),
                "connector": .string("link-" + name), "connectorVersion": .number(name == "stale" ? 0 : 1)
            ])
            var connector = page.updating("id", .string("link-" + name)).updating("kind", .string("connector"))
                .updating("connection", .string(name)).updating("operations", .array(ops.map(JSON.string)))
                .updating("resources", .array(ops.map(JSON.string)))
            if name == "withdrawn" { connector = connector.updating("resourcePurposes", .object([:])) }
            var account = JSON.object(["id": .string(name), "name": .string("Same"), "entry": .string("polar"),
                                       "installation": .string(installation)])
            if name != "missing" { account = account.updating("serviceOperations", .array([.string("sleep")])) }
            accounts.append(account)
            pages += [page, connector]
        }
        let catalog = JSON.object(["revision": .number(7), "workspaceID": .string(UUID().uuidString),
                                   "installations": .array([item]), "bindings": .array(pages),
                                   "connections": .array(accounts)])
        var calls = [ComponentClient.Payload]()
        let client = ComponentClient(area: area) { request in
            if request["action"] == .string("catalog") { return catalog }
            calls.append(request)
            return .object(["expires": .number(1)])
        }
        await client.refresh()
        let choices = HealthReviewChoice.candidates(client, item: item)
        #expect(choices.count == 2)
        #expect(Set(choices.map(\.label)).count == 2)
        #expect(choices.allSatisfy { $0.metric == "sleep" })
        var filter = HealthReviewFilter()
        #expect(filter.selection(choices).isEmpty)
        let one = try #require(choices.first)
        filter.primary = one.id
        #expect(filter.selection(choices) == [one])
        filter.secondary = try #require(choices.last?.id)
        #expect(filter.selection(choices).isEmpty)
        #expect(calls.isEmpty)
        do {
            _ = try await HealthReviewChoice.read(client, item: item, selected: [one], days: 30, through: .now)
            Issue.record("Accepted an expired report")
        } catch {}
        #expect(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call["action"] == .string("healthReview"))
        #expect(call["sources"] == .array([one.selection]))
        #expect(call["days"] == .number(30) && call["metric"] == .string("sleep"))
        #expect(call["heartRate"] == nil && call["unit"] == nil && call["widget"] == nil)
        client.invalidate()
        #expect(HealthReviewChoice.candidates(client, item: item).isEmpty)
    }

    @Test func inclusiveCalendarAndUnits() throws {
        var filter = HealthReviewFilter()
        filter.period = 0
        filter.from = try #require(CivilDate.parse("2024-03-05"))
        filter.through = try #require(CivilDate.parse("2024-03-11"))
        #expect(filter.days == 7)
        filter.through = filter.from
        #expect(filter.days == 1)
        let seven = HealthReviewResult.measurement(.number(25200), unit: "seconds")
        #expect(seven == ccText("7 h", "7 小时"))
        #expect(HealthReviewResult.measurement(nil, unit: "seconds") == ccText("Unknown", "未知"))
        #expect(HealthReviewResult.measurement(.number(0), unit: "seconds") != ccText("Unknown", "未知"))
        #expect(HealthReviewResult.measurement(.number(110), unit: "lb") == "110 lb")
        #expect(HealthReviewResult.measurement(.number(60), unit: "kg") == "60 kg")
        for status in ["empty","partial","offline","denied","rateLimited","unavailable"] {
            #expect(HealthReviewResult.notice(status) != nil)
        }
    }
}
