import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupReservedOAuthTests {
    // Build otherwise-valid signed-payload and package inputs. Keep the names
    // and callback consistent so an unrelated mismatch cannot hide a failure.
    private struct Fixtures {
        let payload, connector: String

        init(_ version: Int) throws {
            var base = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Fixtures/OAuthService")
            if version == 2 { base.append(path: "v2") }
            payload = try String(contentsOf: base.appending(path: "payload.json"), encoding: .utf8)
            connector = try String(contentsOf: base.appending(path: "connector.json"), encoding: .utf8)
        }

        func snapshot(id: String = "demo", api: String = "api.example.com",
                      issuer: String = "auth.example.com", status: String = "active") throws {
            let text = payload.replacingOccurrences(of: "demo", with: id)
                .replacingOccurrences(of: "api.example.com", with: api)
                .replacingOccurrences(of: "auth.example.com", with: issuer)
                .replacingOccurrences(of: "\"active\"", with: "\"\(status)\"")
            _ = try OAuthServiceSnapshot(payload: Data(text.utf8))
        }

        func definition(id: String = "demo", api: String = "api.example.com") throws -> CJ {
            let text = connector.replacingOccurrences(of: "demo", with: id)
                .replacingOccurrences(of: "api.example.com", with: api)
            return try JSONDecoder().decode(CJ.self, from: Data(text.utf8))
        }
    }

    @Test(arguments: [1, 2])
    func dedicatedNamesCannotClaimGenericGrants(_ version: Int) throws {
        let fixtures = try Fixtures(version)
        let groups = [
            "wikipedia", "wikidata", "met", "asana", "trello", "jira", "confluence", "miro",
            "feishu", "lark", "discord", "telegram", "blogger", "mastodon", "polar", "googlehealth",
            "stripe", "shopify", "hubspot", "xero", "ga4", "searchconsole", "sentry", "anilist",
            "nextcloud", "caldav", "carddav"
        ]
        let previous = ["googlecalendar", "googletasks", "googledocs", "googlesheets", "googleslides"]
        let reserved = (groups + previous).flatMap { [$0, $0 + "agent"] } +
            ["youtube", "googlebookslibrary", "outlookcalendar", "mstodo", "onenote"]
        for id in reserved {
            for status in ["active", "disabled", "withdrawn"] {
                #expect(throws: StorageError.self, "\(id) \(status)") { try fixtures.snapshot(id: id, status: status) }
            }
            let body = try fixtures.definition(id: id)
            #expect(throws: StorageError.self, "\(id)") { try OAuthServiceProfile.validateConnector(body, entry: id) }
            for operation in try #require(body["operations"]?.arrayValue) {
                #expect(throws: StorageError.self, "\(id)") { try OAuthServiceProfile.validateReference(operation) }
            }
        }
        // Exact matches only. The extra suffix does not select a dedicated adapter.
        for id in ["demo", "metaverse", "ga4agentagent", "jira-example"] {
            #expect(!HostCapability.isGroupProfile(id))
            try fixtures.snapshot(id: id)
            try OAuthServiceProfile.validateConnector(fixtures.definition(id: id), entry: id)
        }
    }

    @Test(arguments: [1, 2])
    func dedicatedEndpointsCannotBeReusedWithAnotherName(_ version: Int) throws {
        let fixtures = try Fixtures(version)
        let hosts = [
            "app.asana.com", "api.atlassian.com", "api.miro.com", "open.feishu.cn", "open.larksuite.com",
            "www.polaraccesslink.com", "api.trello.com", "api.stripe.com", "sentry.io", "discord.com",
            "api.telegram.org", "api.xero.com", "identity.xero.com", "login.xero.com", "mcp.hubspot.com",
            "myshopify.com", "store.myshopify.com", "auth.store.myshopify.com", "analyticsdata.googleapis.com"
        ]
        for host in hosts {
            #expect(throws: StorageError.self, "API \(host)") { try fixtures.snapshot(api: host) }
            #expect(throws: StorageError.self, "issuer \(host)") { try fixtures.snapshot(issuer: host) }
            let body = try fixtures.definition(api: host)
            #expect(throws: StorageError.self, "connector \(host)") {
                try OAuthServiceProfile.validateConnector(body, entry: "demo")
            }
        }
        for host in ["api.xero.com.example.org", "othermyshopify.com", "myshopify.com.example.org"] {
            try fixtures.snapshot(api: host)
            try fixtures.snapshot(issuer: host)
            try OAuthServiceProfile.validateConnector(fixtures.definition(api: host), entry: "demo")
        }
    }

    @Test func legacyAssignmentsRemainVersioned() throws {
        let legacy = try Fixtures(1), table = try Fixtures(2)
        try legacy.snapshot(id: "zotero", api: "api.zotero.org")
        try OAuthServiceProfile.validateConnector(legacy.definition(id: "zotero", api: "api.zotero.org"), entry: "zotero")
        #expect(throws: StorageError.self) { try table.snapshot(id: "zotero") }
        #expect(throws: StorageError.self) { try table.snapshot(api: "api.zotero.org") }
        #expect(throws: StorageError.self) { try table.snapshot(issuer: "api.zotero.org") }
        for id in ["todoist", "linear", "airtable", "dropbox", "zoom", "trakt"] {
            try table.snapshot(id: id)
        }
    }
}
