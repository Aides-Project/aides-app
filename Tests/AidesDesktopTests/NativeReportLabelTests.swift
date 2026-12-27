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
        #expect(client.connections.count == 3)
        #expect(client.reportAccount(rows[0]) == "North · 北 (12345678-a)")
        #expect(client.reportAccount(rows[0]) != client.reportAccount(rows[1]))
        #expect(client.reportAccount(rows[2]) == "South")
        #expect(NativeReportLabel.name("", id: "234", duplicates: false) == "234")
        #expect(NativeReportLabel.name(alias, id: "234", duplicates: false) == alias)
    }

    @Test func pickerLabelsAreIndependentOfStableSelections() {
        let rows: [ComponentJSON] = [
            .object(["id": .string("11"), "title": .string("Demo")]),
            .object(["id": .string("12"), "title": .string("Demo")]),
            .object(["id": .string("13"), "title": .string("North · 北")]),
            .object(["id": .string("14"), "title": .string(" ")])
        ]
        let options = NativeReportLabel.options(rows)
        #expect(options.map(\.title) == ["Demo (11)", "Demo (12)", "North · 北", "14"])
        #expect(options.map(\.value) == rows.map(\.fieldID))
    }

    @Test func healthTimeoutAndDenialDoNotReportMissingReadings() async {
        let session = HealthTileSession()
        for (code, expected) in [(504, HealthTileSession.Result.timedOut), (403, .denied), (429, .rateLimited)] {
            await session.show(.weight, source: "Google Health", until: .now.addingTimeInterval(60), current: { true }) {
                throw ServerError.response(status: code, message: "secret")
            }?.value
            #expect(session.result == expected)
        }
        session.clear()
        #expect(session.result == nil && session.deadline == nil)
    }
}
