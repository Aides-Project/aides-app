import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AutomationResultCacheTests {
    @Test func revocationClearsResultBeforeCatalogReturnsAndReconnectDoesNotRestoreIt() async {
        var version = 1
        var hold: CheckedContinuation<Void, Never>?
        let client = ComponentClient(area: UUID()) { payload in
            let action = payload["action"]?.stringValue
            let revision = ComponentJSON.number(Double(version))
            if action == "revision" { return .object(["revision":revision]) }
            if version == 2 { await withCheckedContinuation { hold = $0 } }
            if version == 3 { throw URLError(.networkConnectionLost) }
            let fields: [String:ComponentJSON] = version == 1 ? ["result":.string("synthetic")] : [:]
            return .object(["revision":revision, "installations":.array([]), "rules":.array([.object(fields)])])
        }
        await client.refresh()
        #expect(client.rules.first?["result"] == .string("synthetic"))
        version = 2
        let pending = Task { await client.refresh() }
        while hold == nil { await Task.yield() }
        #expect(client.rules.isEmpty)
        hold?.resume()
        await pending.value
        #expect(client.rules.first?["result"] == nil)
        version = 3
        await client.refresh()
        #expect(client.rules.isEmpty)
        version = 4
        await client.refresh(force: true)
        #expect(client.rules.first?["result"] == nil)
    }
}
