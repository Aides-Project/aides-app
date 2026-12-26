import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct NextcloudSignInTests {
    let workspace = UUID(), installation = UUID(), account = UUID(), previous = UUID()
    let endpoint = "https://cloud.example:8443/work"

    func item(_ entry: String) -> ComponentJSON {
        let source = ComponentServiceSource.source(entry)!
        let connector: ComponentJSON = .object([
            "connections": .array([.object(["id": .string(entry), "origin": .string(source.origin)])]),
            "operations": .array([.object(["connection": .string(entry), "execution": .object(["adapter": .string("host")])])])
        ])
        return .object(["id": .string(installation.uuidString), "manifest": .object(["id": .string(source.component)]),
                        "connectors": .object([entry: connector])])
    }

    func service(_ entry: String = "nextcloud") throws -> NextcloudSignIn {
        let required = ["nextcloud":"dav.list","caldav":"cal.read","carddav":"card.read"][entry]!
        let old = AccountConnectionSummary(id: previous, installation: installation, component: "Example",
            entry: entry, declaration: entry, method: "appPassword", name: "Work", scopes: [required,"obsolete"],
            owner: nil, paused: false, status: .disconnected, bindings: [])
        let group = WorkspaceAccountSummary(id: account, provider: "Nextcloud", name: "Work", paused: false,
            category: nil, expectedExpiry: nil, reminderEnabled: false, connections: [old])
        let directory = WorkspaceAccountDirectory(workspaceID: workspace, revision: 2, accounts: [group])
        let options = ComponentAccountAccess(pairedCallbacks: true, profiles: [], manualScopes: [required,"new"])
        let value = NextcloudSignIn(entry: entry, item: item(entry), access: options, directory: directory, connections: [])
        return try #require(value)
    }

    @Test(arguments: ["nextcloud", "caldav", "carddav"])
    func exactAccountAndOldPermissions(entry: String) throws {
        let config = try service(entry)
        func fields(_ target: NextcloudSignIn.Target, _ chosen: Set<String>, _ confirmed: Bool = true) -> ComponentClient.Payload? {
            config.fields(target: target, address: endpoint, privateNetwork: false, name: "Work",
                          selected: chosen, confirmed: confirmed)
        }
        let read: Set<String> = [config.required]
        #expect(config.scopes(.reconnect(previous)) == [config.required])
        #expect(fields(.new, read, false) == nil)
        #expect(fields(.new, ["new"]) == nil)
        #expect(fields(.identity(UUID()), read) == nil)
        #expect(fields(.reconnect(previous), read.union(["new"])) == nil)
        let grouped = try #require(fields(.identity(account), read))
        #expect(grouped["identity"] == .string(account.uuidString))
        #expect(grouped["reauthorizeConnection"] == nil)
        let repeatLogin = try #require(fields(.reconnect(previous), read))
        #expect(repeatLogin["entry"] == .string(entry))
        #expect(repeatLogin["identity"] == nil)
        #expect(repeatLogin["reauthorizeConnection"] == .string(previous.uuidString))
        #expect(repeatLogin["secret"] == nil && repeatLogin["subject"] == nil)
    }

    @Test func exactBrowserRoute() {
        let flow = "/login/v2/flow/fixture-only-nonce"
        for base in ["https://cloud.example", endpoint] {
            #expect(NextcloudSignIn.browser(base + flow, endpoint: base) != nil)
            #expect(NextcloudSignIn.browser(base + "/index.php" + flow, endpoint: base) != nil)
        }
        for fake in ["https://cloud.example/work", "https://cloud.example:8443/work2",
                     "https://external.example:8443/work", "https://user@cloud.example:8443/work",
                     "http://cloud.example:8443/work", endpoint + "/%2e%2e"] {
            #expect(NextcloudSignIn.browser(fake + flow, endpoint: endpoint) == nil)
        }
        #expect(NextcloudSignIn.browser(endpoint + flow + "?go=elsewhere", endpoint: endpoint) == nil)
        #expect(!NextcloudSignIn.valid("https://cloud.local", privateNetwork: false))
        #expect(NextcloudSignIn.valid("https://cloud.local", privateNetwork: true))
        #expect(!NextcloudSignIn.valid(endpoint + "/remote.php/dav", privateNetwork: false))
    }

    @Test func waitsOnOriginalRevisionAndReadsBackConnection() async throws {
        let flow = UUID(), result = UUID()
        let options = try service()
        let fields = try #require(options.fields(target: .new, address: endpoint, privateNetwork: false, name: "Work",
                                                selected: ["dav.list"], confirmed: true))
        var polls = 0, begins = 0
        let client = ComponentClient(area: nil) { input in
            switch input["action"] {
            case .string("catalog"):
                let row: ComponentJSON = .object(["id": .string(result.uuidString), "installation": .string(installation.uuidString),
                    "entry": .string("nextcloud"), "declaration": .string("nextcloud"), "method": .string("appPassword"),
                    "origin": .string("https://nextcloud.invalid"), "scopes": .array([.string("dav.list")])])
                return .object(["workspaceID": .string(workspace.uuidString), "revision": .number(polls == 2 ? 3 : 2),
                    "installations": .array([item("nextcloud")]), "connections": .array(polls == 2 ? [row] : [])])
            case .string("nextcloudPoll"):
                #expect(input["revision"] == .number(2))
                #expect(input["hostCapabilities"] == HostCapability.advertisement)
                #expect(input["flow"] == .string(flow.uuidString))
                #expect(input["login"] == nil && input["token"] == nil)
                polls += 1
                if polls == 1 { return .object(["status": .string("waiting")]) }
                return .object(["status": .string("connected"), "connection": .string(result.uuidString)])
            default: throw ServerError.invalidResponse
            }
        }
        await client.refresh(force: true)
        let session = ComponentOAuthSession(current: { true }, begin: { input in
            begins += 1
            #expect(input == fields)
            return .object(["login": .string(endpoint + "/login/v2/flow/test-only-address"), "flow": .string(flow.uuidString)])
        }, cancel: { _ in Issue.record("A completed login should not be cancelled.") })
        let receipt = try await client.signInToNextcloud(fields, session: session, open: { _ in true }, interval: .zero)
        #expect(receipt == result)
        #expect(begins == 1 && polls == 2)
        #expect(client.revision == 3)
        #expect(!client.busy)
    }

    @Test(arguments: ["closed", "browser", "expiry"])
    func cancelsAndNeverReplaysFlow(reason: String) async throws {
        let flow = UUID()
        let options = try service()
        let fields = try #require(options.fields(target: .new, address: endpoint, privateNetwork: false, name: "Work",
                                                selected: ["dav.list"], confirmed: true))
        let client = ComponentClient(area: nil) { input in
            #expect(input["action"] == .string("catalog"))
            return .object(["workspaceID": .string(workspace.uuidString), "revision": .number(2),
                            "installations": .array([item("nextcloud")])])
        }
        await client.refresh(force: true)
        var current = true, cancelled = [ComponentJSON]()
        let session = ComponentOAuthSession(current: { current }, begin: { _ in
            if reason == "closed" { current = false }
            return .object(["login": .string(endpoint + "/login/v2/flow/test-only-address"), "flow": .string(flow.uuidString)])
        }, cancel: { cancelled.append($0) })
        do {
            _ = try await NextcloudSignIn.authorize(fields, client: client, session: session,
                open: { _ in reason == "expiry" }, lifetime: reason == "expiry" ? .milliseconds(20) : .seconds(1))
            Issue.record("Unexpected login")
        } catch {}
        #expect(cancelled == [.string(flow.uuidString)])
    }
}
