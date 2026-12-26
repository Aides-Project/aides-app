#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AdditionalSourceTests {
    typealias JSON = ComponentJSON

    @Test func addingASourceDoesNotCopyOrResetOtherGrants() async throws {
        let area = UUID()
        let installation = JSON.string(UUID().uuidString)
        let entry = JSON.object(["id": .string("tasks"), "name": .string("Tasks")])
        let actions = ["list", "save", "delete"]
        let options = actions.map {
            JSON.object(["id": .string($0), "name": .string($0),
                         "availability": .array([.string("view")])])
        }
        let item = JSON.object([
            "id": installation, "generation": .string(UUID().uuidString), "source": .string("local"),
            "memberAreas": .array([.string(area.uuidString)]),
            "connectors": .object(["tasks": .object(["operations": .array(options)])]),
            "manifest": .object(["id": .string("tasks"), "name": .string("Tasks"),
                "version": .string("1.1.0"), "connectors": .array([entry])])
        ])
        let other = item.updating("id", .string(UUID().uuidString))
            .updating("generation", .string(UUID().uuidString))
        let existing = JSON.object([
            "id": .string(UUID().uuidString), "version": .number(1), "area": .string(area.uuidString),
            "name": .string("Work"), "kind": .string("connector"), "entry": .string("tasks"),
            "installation": installation, "enabled": .bool(true), "operations": .array([.string("list")]),
            "resources": .array([.string("previous")])
        ])
        let paused = existing.updating("id", .string(UUID().uuidString)).updating("enabled", .bool(false))
        let catalog = JSON.object([
            "workspaceID": .string(UUID().uuidString), "activationVersion": .number(1),
            "revision": .number(3), "areaEnabled": .bool(true), "memberships": .bool(true),
            "installations": .array([item, other]), "bindings": .array([existing, paused])
        ])
        let client = ComponentClient(area: area) { request in
            #expect(request["action"] == .string("catalog"))
            return catalog
        }
        await client.refresh()
        func session(_ package: JSON, _ row: JSON?) -> ComponentBindingSession? {
            ComponentBindingSession(client: client, revision: 3, item: package, entry: entry,
                                    kind: "connector", existing: row)
        }
        let fresh = try #require(session(item, nil)).draft.value
        #expect(Set(fresh.strings("operations")) == Set(actions))
        #expect(!fresh.flag("eligible"))
        #expect(fresh.items("resources").isEmpty)
        #expect(fresh["id"] == nil && fresh["connection"] == nil)
        for row in [existing, paused] {
            let current = try #require(session(item, row)).draft.value
            #expect(current.strings("operations") == ["list"])
            #expect(current.flag("enabled") == row.flag("enabled"))
            #expect(current["id"] == row["id"])
            #expect(session(other, row) == nil)
        }
        #expect(client.bindings == [existing, paused])
    }
}
#endif
