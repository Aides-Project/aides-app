#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// Exercise the server's old-binding branch on a copy of an isolated, paired
/// workspace. ComponentActivationContractTests exercises the full request.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ComponentRepairTests {
    private func repair(_ state: inout ServerState, _ w: LegacyCalendarFixture, _ binding: ComponentBinding,
                        connector: UUID? = nil, grant: CJ? = nil) throws -> ComponentBinding {
        var row: [String:CJ] = ["status": .string("ready"), "kind": .string(binding.kind.rawValue),
                                "entry": .string(binding.entry), "version": .int(binding.version), "binding": .id(binding.id)]
        if binding.kind == .connector { row["operations"] = .array([.string("list"), .string("agenda")]) }
        if connector != nil { row["connector"] = .string("calendar") }
        return try state.repairBinding(.object(row), area: w.area, installation: w.installation, connector: connector,
                                       slots: grant.map { ["calendar": $0] }, registry: w.registry, device: w.f.peer)
    }

    private func dataset(_ state: ServerState, _ source: ComponentBinding) throws -> ComponentDataset {
        let definition = try #require(state.installed?[source.component]?.definition(source)?["datasets"]?.list.first)
        return ComponentDataset(area: source.area, name: "Practice", definition: definition,
                                manager: UUID(uuidString: source.component))
    }

    @Test func updateInPlaceKeepsHiddenLayoutNamesAndReviewBoundary() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let source = try #require(w.connector)
        let card = try #require(w.widget)
        let layout = CJ.object(["hidden": .bool(true), "size": .string("large"), "order": .int(7), "name": .string("Hidden")])
        state.components.widgetLayout = [card.id: layout]
        state.components.widgetRevision = 4
        let approval = UUID()
        state.components.receipts[approval] = .object(["page": .id(card.id), "status": .string("waiting"), "payload": .string("old")])
        var settings = try #require(state.components.settings[card.id]?.objectValue)
        settings["name"] = .string("本周安排")
        settings["order"] = .int(3)
        settings["size"] = .string("small")
        settings["expires"] = .int(2_500_000_000)
        settings["configuration"] = .object([:])
        state.components.settings[card.id] = .object(settings)
        #expect(state.componentRepair(source).missing == ["calendar"])
        let data = try dataset(state, source)
        state.components.datasets[data.id] = data
        let grant = CJ.object(["dataset": .id(data.id), "permissions": .array([.string("read"), .string("manage")])])
        let saved = try repair(&state, w, source, grant: grant)
        #expect(saved.id == source.id && saved.version == source.version + 1)
        #expect(state.components.settings[source.id]?["operations"]?.strings == ["list", "agenda"])
        #expect(state.components.settings[source.id]?["timeZone"] == .string("UTC"))
        #expect((try? state.pageConnector(card)) == nil)
        #expect(throws: (any Error).self) { try repair(&state, w, card, connector: UUID()) }
        let updated = try repair(&state, w, card, connector: saved.id)
        #expect(updated.id == card.id && updated.version == card.version + 1)
        #expect(try state.pageConnector(updated).id == saved.id)
        settings["connectorVersion"] = .int(saved.version)
        #expect(state.components.settings[card.id] == .object(settings))
        #expect(state.components.widgetLayout == [card.id: layout])
        #expect(state.components.widgetRevision == 4)
        #expect(state.components.receipts[approval]?["status"] == .string("denied"))
        #expect(state.components.receipts[approval]?["payload"] == nil)
        #expect(throws: (any Error).self) { try repair(&state, w, source, grant: grant) }
        let again = try repair(&state, w, saved, grant: grant)
        let sameCard = try repair(&state, w, updated, connector: saved.id)
        #expect(again.generation == saved.generation && sameCard.generation == updated.generation)
        #expect(state.bindings?.count == 2 && state.components.datasets.count == 1)
    }

    @Test func distinguishUnconfiguredRevokedLostQuarantinedAndScoped() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let source = try #require(w.connector)
        let card = try #require(w.widget)
        let data = try dataset(state, source)
        state.components.settings[card.id] = .object(["connector": .id(source.id), "connectorVersion": .int(source.version + 1)])
        #expect(state.componentRepair(card).issue == "connectorChanged")
        state.components.settings[card.id] = .object(["connector": .id(UUID())])
        #expect(state.componentRepair(card).issue == "connectorChanged")
        let index = try #require(state.bindings?.firstIndex { $0.id == source.id })
        state.bindings?[index].projects = [w.f.project.id]
        #expect(state.componentRepair(source).issue == "projectRestricted")
        state.bindings?[index].projects = []
        state.bindings?[index].enabled = false
        #expect(state.componentRepair(source).issue == "disabled")
        state.bindings?[index].enabled = true
        state.components.settings[source.id] = .object(["expires": .int(1)])
        #expect(state.componentRepair(source).issue == "expired")
        state.components.settings[source.id] = .object(["slots": .object([:])])
        #expect(state.componentRepair(source).issue == "datasetPermission")
        state.components.settings[source.id] = .object(["dataset": .id(data.id)])
        #expect(state.componentRepair(source).issue == "datasetMissing")
        #expect(throws: (any Error).self) { try repair(&state, w, source) }
        state.components.datasets[data.id] = data
        state.components.datasets[data.id]?.copiesVerified = false
        #expect(state.componentRepair(source).issue == "datasetQuarantined")
        let foreign = ComponentDataset(area: UUID(), name: "Practice", definition: data.definition, manager: w.installation)
        state.components.datasets[foreign.id] = foreign
        state.components.settings[source.id] = .object(["dataset": .id(foreign.id)])
        #expect(state.componentRepair(source).issue == "datasetOwnership")
        #expect(state.components.settings[source.id]?["dataset"] == .id(foreign.id))
        #expect(state.bindings?[index].version == source.version)
    }

    @Test func legacyReaderRetainsProjectionAndCannotSubstituteAnotherDataset() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let source = try #require(w.connector)
        var data = try dataset(state, source)
        data.manager = UUID()
        data.records["events"] = [.object(["id": .string("old"), "version": .int(8), "date": .string("2024-02-29"),
                                          "time": .string(""), "timeZone": .string(""), "title": .string("All day")])]
        state.components.datasets[data.id] = data
        state.components.settings[source.id] = .object(["dataset": .id(data.id)])
        let projection = try #require(state.componentRepair(source).slots["calendar"])
        #expect(projection["permissions"]?.strings == ["read"])
        #expect(projection["fields"]?["events"]?.strings == ["date", "id", "time", "timeZone", "title"])
        state.components.settings[source.id] = .object(["slots": .object(["calendar": projection])])
        let elevated = CJ.object(["dataset": .id(data.id), "permissions": .array([.string("read"), .string("manage")])])
        #expect(throws: (any Error).self) { try repair(&state, w, source, grant: elevated) }
        let replacement = try dataset(state, source)
        state.components.datasets[replacement.id] = replacement
        let changed = CJ.object(["dataset": .id(replacement.id), "permissions": .array([.string("read"), .string("manage")])])
        #expect(throws: (any Error).self) { try repair(&state, w, source, grant: changed) }
        let saved = try repair(&state, w, source, grant: projection)
        #expect(state.components.settings[saved.id]?["slots"]?["calendar"] == projection)
        #expect(state.components.datasets[data.id]?.manager == data.manager)
        #expect(state.components.datasets[data.id]?.records["events"] == data.records["events"])
        let write = CJ.object(["slot": .string("calendar"), "collection": .string("events"), "action": .string("commit")])
        #expect(throws: ComponentAdapterError.denied) { try state.storageAccess(saved, execution: write) }
    }

    @Test func migrationRequiresSeparateReviewAndPreservesAllDayRecord() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let source = try #require(w.connector)
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
        let archive = try Data(contentsOf: URL(fileURLWithPath: root).appending(path: "comp-calendar/dist/calendar-1.0.0.zip"))
        try #require(LocalImport.digest(archive) == "2be3ec70b6bfa2a540e3021dbe74392d4731a4e77d3edb4b039e3bc1e566857c")
        let files = try ComponentArchive.unpack(archive).files
        let (_, definitions) = try PackageContract(files: files).validate()
        let spec = try #require(definitions["connector/calendar.json"]?["datasets"]?.list.first)
        var data = ComponentDataset(area: w.area, name: "Old", definition: spec, manager: w.installation)
        data.records["events"] = [.object(["id": .string("old"), "version": .int(8), "date": .string("2024-02-29"),
                                          "title": .string("All day")])]
        state.components.datasets[data.id] = data
        state.components.settings[source.id] = .object(["dataset": .id(data.id)])
        #expect(state.componentRepair(source).issue == "datasetMigration")
        #expect(throws: (any Error).self) { try repair(&state, w, source) }
        let index = try #require(state.bindings?.firstIndex { $0.id == source.id })
        state.bindings?[index].enabled = false
        #expect(state.componentRepair(source).issue == "datasetMigration")
        var p: [String:CJ] = ["action": .string("migrationPreview"), "area": .id(w.area),
                              "dataset": .id(data.id), "installation": .id(w.installation)]
        let preview = try state.editDataset(.object(p), in: w.registry)
        p["action"] = .string("transfer")
        #expect(throws: (any Error).self) { try state.editDataset(.object(p), in: w.registry) }
        #expect(state.components.datasets[data.id]?.definition == spec)
        let ticket = try #require(preview["migration"])
        p["migration"] = ticket
        _ = try state.editDataset(.object(p), in: w.registry)
        let event = try #require(state.components.datasets[data.id]?.records["events"]?.first)
        #expect(event["id"] == .string("old") && event["version"] == .int(8))
        #expect(event["date"] == .string("2024-02-29") && event["title"] == .string("All day"))
        #expect(event["time"] == .string("") && event["timeZone"] == .string(""))
        #expect(state.bindings?[index].enabled == false)
        #expect(state.components.settings[source.id]?["dataset"] == nil)
        #expect(state.components.datasets.count == 1)
    }
}
#endif
