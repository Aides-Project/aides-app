import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct GroupSourceResourceTests {
    private typealias JSON = ComponentJSON

    private func selection(_ id: String, slot: String = "site", profile: String? = nil) throws -> ServiceResourceSelection {
        let operation = JSON.object(["id": .string("report"), "connection": .string(id),
            "resources": .array([.string(slot)]), "execution": .object(["adapter": .string("host"),
                "profile": .object(["id": .string(profile ?? id)])])])
        let connector = JSON.object(["operations": .array([operation]),
            "resources": .array([.object(["id": .string(slot), "type": .string("resource")])])])
        return try #require(ServiceResourceSelection(connector: connector, entry: id, installation: "fixture"))
    }

    @Test func onlySearchConsoleAcceptsASitePrefixAsAnOpaqueResource() throws {
        for id in ["searchconsole", "searchconsoleagent"] {
            let source = try selection(id)
            for site in ["sc-domain:example.org", "https://example.org/News/", "http://example.org/"] {
                #expect(source.validID(site))
            }
            for site in ["https://name@example.org/", "https://example.org/?key=secret",
                         "https://example.org/#part", "sc-domain:example.org/a", "file:///example",
                         "https://", "https://example.org/\n", "sc-domain:.example.org"] {
                #expect(!source.validID(site))
            }
            #expect(try !selection(id, slot: "other").validID("https://example.org/"))
            #expect(try !selection("other", profile: id).validID("https://example.org/"))
        }
        for id in ["ga4", "ga4agent"] {
            let source = try selection(id, slot: "property")
            #expect(source.validID("123/456"))
            #expect(!source.validID("123/0456"))
            #expect(!source.validID("https://example.org/"))
        }
    }

    @Test func discoveryIsANarrowingOfSelectedActionsOnly() throws {
        for (id, list, slot) in [("ga4", "properties", "property"), ("searchconsole", "sites", "site")] {
            let origin = "https://api.example"
            let execution = JSON.object(["adapter": .string("host"), "profile": .object(["id": .string(id)])])
            let read = JSON.object(["id": .string(list), "connection": .string(id), "execution": execution])
            let report = read.updating("id", .string("report")).updating("resources", .array([.string(slot)]))
            let connector = JSON.object(["operations": .array([read, report]),
                "connections": .array([.object(["id": .string(id), "origin": .string(origin)])]),
                "resources": .array([.object(["id": .string(slot), "type": .string("resource")])])])
            let service = try #require(ServiceResourceSelection(connector: connector, entry: id, installation: "fixture"))
            let account = JSON.object(["id": .string(UUID().uuidString), "entry": .string(id),
                "installation": .string("fixture"), "origin": .string(origin), "declaration": .string(id),
                "method": .string("oauth"), "serviceOperations": .array([.string(list), .string("report")])])
            let binding = JSON.object(["entry": .string(id), "installation": .string("fixture"),
                "connection": account["id"]!, "operations": account["serviceOperations"]!])
            #expect(service.discoveryOnly(binding, account: account) == list)
            #expect(service.discoveryOnly(binding, account: nil) == nil)
            let off = binding.updating("operations", .array([.string("report")]))
            #expect(service.discoveryOnly(off, account: account) == nil)
            #expect(!service.valid(off, account: account))
            #expect(service.valid(binding.updating("operations", .array([.string(list)])), account: account))
            #expect(!service.valid(binding, account: account.updating("entry", .string("other"))))
        }
    }

    @Test func metricResourcesAndBotsStayWithTheirExplicitSource() throws {
        let health = try selection("googlehealth", slot: "metric")
        #expect(health.healthMetrics(["googlesleep", "exercise"]) == ["sleep", "activity"])
        #expect(health.healthMetrics(["weight"]) == ["weight"])
        #expect(!health.validID("training"))
        let polar = try selection("polar", slot: "metric")
        #expect(polar.healthMetrics(["training"]) == ["training"])
        #expect(!polar.validID("weight"))
        let asana = try selection("asana", slot: "project")
        #expect(asana.validID("asana.42.108"))
        #expect(!asana.validID("asana.0.108"))
        let telegram = try selection("telegram", slot: "telegram")
        #expect(telegram.fixed == "telegram")
        #expect(!telegram.validID("discord"))
        let discord = try selection("discord", slot: "discord")
        #expect(discord.fixed == "discord")
        #expect(!discord.validID("telegram"))
    }

    @Test func manualPrincipalsAreNotGeneratedOrTakenFromAccountLabels() throws {
        for (id, subject) in [("stripe", "acct_Demo"), ("trello", "abcdef1234567890abcdef12"), ("sentry", "2048")] {
            let source = try #require(ComponentServiceSource.source(id))
            var draft = ComponentAccountDraft(name: "Account", scopeText: "read")
            draft.prepareService(source)
            #expect(source.needsLogin)
            #expect(draft.subject.isEmpty)
            #expect(!source.validSubject(draft.name))
            #expect(source.validSubject(subject))
        }
    }
}
