import AidesCore
@testable import AidesDesktop
import Foundation
import Testing

@MainActor
struct NativeReportLabelTests {
    @Test func aliasesAndLegacyNamesAreDistinctWithoutChangingContent() async {
        let ids = ["12345678-a", "12345678-b", "76543210-c"]
        let alias = "North · 北"
        let rows = ids.map { id in
            ComponentJSON.object(["id": .string(id), "entry": .string("shop"), "name": .string(alias)])
        }
        let access = ids.map { id in
            (id, ComponentJSON.object(["label": .string(id == ids[2] ? "South" : alias), "status": .string("active")]))
        }
        let catalog = ComponentJSON.object(["revision": .number(1), "workspaceID": .string(UUID().uuidString),
            "installations": .array([]), "connections": .array(rows), "accountAccess": .object(Dictionary(uniqueKeysWithValues: access))])
        let client = ComponentClient(area: UUID()) { _ in catalog }
        await client.refresh()
        #expect(client.reportAccount(rows[0]) == "North · 北 (12345678-a)")
        #expect(client.reportAccount(rows[0]) != client.reportAccount(rows[1]))
        #expect(client.reportAccount(rows[2]) == "South")
        #expect(NativeReportLabel.name("", id: "234", duplicates: false) == "234")
        #expect(NativeReportLabel.name(alias, id: "234", duplicates: false) == alias)
    }
}
