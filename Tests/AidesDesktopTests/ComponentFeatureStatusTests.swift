import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentFeatureStatusTests {
    @Test func oneBlockedOperationDoesNotHideTheDifferenceBetweenProposedAndEnabled() async {
        typealias JSON = ComponentJSON
        let area = UUID(), grant = UUID()
        let installation = JSON.string(UUID().uuidString)
        let local = JSON.object(["id": .string("local"), "selected": .bool(true), "available": .bool(true)])
        let blocked = JSON.object(["id": .string("sync"), "selected": .bool(true), "available": .bool(false),
                                   "reason": .string("account"), "connection": .string("profile")])
        let source = JSON.object(["operations": .array([local, blocked]),
                                  "connections": .array([.object(["id": .string("profile")])])])
        let item = JSON.object(["id": installation, "memberAreas": .array([.string(area.uuidString)]),
                                "connectors": .object(["main": source])])
        let row = JSON.object(["kind": .string("connector"), "entry": .string("main"), "status": .string("ready"),
                               "binding": .string(grant.uuidString), "version": .number(2), "options": .array([local, blocked]),
                               "operations": .array([.string("local")]), "selected": .array([.string("local"), .string("sync")])])
        let binding = row.updating("id", row["binding"]).updating("installation", installation)
            .updating("area", .string(area.uuidString)).updating("enabled", .bool(true))
        let catalog = JSON.object(["workspaceID": .string(UUID().uuidString), "revision": .number(2),
                                   "memberships": .bool(true), "areaEnabled": .bool(true),
                                   "bindings": .array([binding]), "installations": .array([item])])
        let client = ComponentClient(area: area) { _ in catalog }
        await client.refresh(force: true)
        for confirmed in [false, true] {
            let current = row.updating("unchanged", .bool(confirmed))
            let status = ComponentCapabilitySummary(rows: [current], item: item, client: client,
                                                    services: .init(["main": .approval]), pending: [])
            let expected = confirmed ? ccText("Enabled in this Area", "已在此领域启用") : ccText("Selected for review", "已选，待确认")
            #expect(status.operationNote(current, option: local) == expected)
            #expect(status.group(for: current, option: blocked)?.serviceBlocked == true)
            #expect(status.operationNote(current, option: blocked) != expected)
        }
        let unverified = row.updating("unchanged", .bool(true))
        let unknown = ComponentCapabilitySummary(rows: [unverified], item: item, client: client,
                                                services: .init(["main": .approval]), pending: nil)
        #expect(unknown.group(for: unverified)?.id == "unknown")
        #expect(unknown.operationNote(unverified, option: local) == nil)
    }
}
