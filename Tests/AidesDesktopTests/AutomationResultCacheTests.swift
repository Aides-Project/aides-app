import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AutomationResultCacheTests {
    @MainActor private final class Catalog {
        var version = 1
        weak var client: ComponentClient?
    }

    @Test func revocationClearsResultBeforeCatalogReturnsAndReconnectDoesNotRestoreIt() async {
        let host = Catalog()
        let client = ComponentClient(area: UUID()) { payload in
            let action = payload["action"]?.stringValue
            let version = host.version
            let revision = ComponentJSON.number(Double(version))
            if action == "revision" { return .object(["revision":revision]) }
            if version == 2 { #expect(host.client?.rules.isEmpty == true) }
            if version == 3 { throw URLError(.networkConnectionLost) }
            let fields: [String:ComponentJSON] = version == 1 ? ["result":.string("synthetic")] : [:]
            return .object(["revision":revision, "installations":.array([]), "rules":.array([.object(fields)])])
        }
        host.client = client
        await client.refresh()
        #expect(client.rules.first?["result"] == .string("synthetic"))
        host.version = 2
        await client.refresh()
        #expect(client.revision == 2)
        #expect(client.rules.first?["result"] == nil)
        host.version = 3
        await client.refresh()
        #expect(client.rules.isEmpty)
        host.version = 4
        await client.refresh(force: true)
        #expect(client.rules.first?["result"] == nil)
    }
}
