#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct LegacyCalendarSyncTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
    func pairedReadersSeeMembershipAndCardButNeitherPageNorStorage() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let connector = try #require(w.connector)
        let widget = try #require(w.widget)
        let state = await w.f.service.store.snapshot()
        let board = try #require(state.devices)
        #expect(board.profiles.map(\.id) == [w.f.peer])
        #expect(board.host == nil)
        let package = try #require(state.installed?[w.installation.uuidString])
        #expect(package.manifest.version == "1.3.0")
        #expect(package.manifest.connectors?.map(\.id) == ["calendar"])
        let operations = try #require(package.definition(connector)?["operations"]?.list)
        let list = try #require(operations.first(where: { $0["id"] == .string("list") })?["execution"])
        #expect(list["adapter"] == .string("storage") && list["slot"] == .string("calendar"))
        #expect(try state.activeBinding(connector.id).enabled)
        #expect(try state.pageConnector(widget).id == connector.id)
        #expect(throws: ComponentAdapterError.denied) { try state.storageAccess(connector, execution: list) }

        for reader in [w.f.owner, w.f.peer] {
            let center = try await w.call("catalog", device: reader)
            let row = try #require(center["installations"]?.list.first)
            #expect(row["id"] == .id(w.installation) && row["bindingCount"] == .int(2))
            #expect(row["memberAreas"] == .array([.id(w.area)]) && row["pausedMemberAreas"] == .array([]))
            #expect(row["pausedComponentAreas"] == .array([]))
            let area = try await w.call("catalog", ["area": .id(w.area)], device: reader)
            #expect(area["areaEnabled"] == .bool(true) && area["revision"] == center["revision"])
            #expect(area["componentsAlwaysOn"] == .int(1) && area["componentPause"] == nil)
            #expect(area["datasets"] == .array([]))
            let bindings = try #require(area["bindings"]?.list)
            #expect(bindings.count == 2 && !bindings.contains { $0["kind"] == .string("view") })
            for item in bindings {
                #expect(item["enabled"] == .bool(true) && item["projects"] == .array([]) && item["expires"] == nil)
            }
            let source = try #require(bindings.first { $0["id"] == .id(connector.id) })
            #expect(source["slots"] == nil && source["dataset"] == nil)
            #expect(Set(source["operations"]?.strings ?? []) == Set(["list", "commit", "agenda", "schedule"]))
            let card = try #require(bindings.first { $0["id"] == .id(widget.id) })
            #expect(card["connector"] == .id(connector.id) && card["connectorVersion"] == .int(connector.version))
            #expect(card["widgetLayout"] == nil)
            let page = try await w.call("page", ["binding": .id(widget.id), "area": .id(w.area),
                "version": .int(widget.version), "presentationVersion": .int(4)], device: reader)
            #expect(page["page"]?["target"] == .string("calendar"))
            #expect(page["page"]?["dataSources"]?.list.first?["operation"] == .string("agenda"))
        }
        let after = await w.f.service.store.snapshot()
        #expect(after.contextRevision == state.contextRevision && after.components.datasets.isEmpty)
        #expect(after.bindings?.count == 2 && after.components.settings == state.components.settings)
    }

    /// Positive control for the old manual workflow. No registration or
    /// system Calendar permission is necessary to use workspace storage.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
    func explicitSetupEnablesWorkspaceReadWhileBoardStillHasNoHost() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let connector = try #require(w.connector)
        let widget = try #require(w.widget)
        let dataset = try await w.call("createDataset", ["area": .id(w.area), "name": .string("Synthetic"),
            "entry": .string("calendar"), "installation": .id(w.installation)]).identifier("dataset")
        let grant = CJ.object(["dataset": .id(dataset), "permissions": .array([.string("read"), .string("manage")])])
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("connector"),
            "entry": .string("calendar"), "id": .id(connector.id), "version": .int(connector.version),
            "operations": .array(["list", "commit", "agenda", "schedule"].map(CJ.string)),
            "slots": .object(["calendar": grant]), "timeZone": .string("UTC")
        ])])
        let stale = await w.f.service.store.snapshot()
        #expect(throws: (any Error).self) { try stale.pageConnector(widget) }
        #expect(stale.bindings?.contains { $0.kind == .view } == false)
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("view"),
            "entry": .string("calendar"), "connector": .id(connector.id)
        ])])
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("widget"),
            "entry": .string("agenda"), "id": .id(widget.id), "version": .int(widget.version),
            "connector": .id(connector.id)
        ])])
        let current = await w.f.service.store.snapshot()
        let page = try #require(current.bindings?.first { $0.kind == .view })
        let card = try current.activeBinding(widget.id)
        #expect(try current.pageConnector(page).version == connector.version + 1)
        #expect(try current.pageConnector(card).version == connector.version + 1)
        #expect(current.components.datasets.count == 1 && current.devices?.host == nil)
        let result = try await w.call("invoke", [
            "area": .id(w.area), "binding": .id(page.id), "version": .int(page.version),
            "requestID": .id(UUID()), "operation": .string("list"), "source": .string("rows"),
            "readOnly": .bool(true), "input": .object([:]), "presentationVersion": .int(4)
        ], device: w.f.owner)
        #expect(result["data"]?["items"] == .array([]))
    }
}
#endif
