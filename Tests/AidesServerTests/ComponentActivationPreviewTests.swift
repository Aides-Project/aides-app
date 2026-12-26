#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ComponentActivationPreviewTests {
    private func input(_ w: LegacyCalendarFixture, state: ServerState,
                       intent: [String:CJ] = [:]) throws -> [String:CJ] {
        let package = try #require(state.installed?[w.installation.uuidString])
        return [
            "activationVersion": .int(1), "area": .id(w.area), "workspaceID": .id(try #require(state.workspaceID)),
            "installation": .id(w.installation), "generation": .id(try #require(package.generation)),
            "version": .string(package.manifest.version), "revision": .int(state.contextRevision ?? 0),
            "hostCapabilities": HostCapability.advertisement,
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": .object(intent)
        ]
    }

    private func entry(_ result: CJ, _ kind: String) throws -> CJ {
        try #require(result["entries"]?.list.first { $0["kind"] == .string(kind) })
    }

    @Test func disabledWriteAlsoBlocksProposalsWithoutLosingReadOrRestoringAfterRepair() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let before = await w.f.service.store.snapshot()
        let selected = ["list", "agenda", "schedule"]
        var fields = try input(w, state: before, intent: [
            "operations": .object(["calendar": .array(selected.map(CJ.string))])
        ])
        let preview = try await w.call("activationPreview", fields)
        let second = try await w.call("activationPreview", fields)
        #expect(preview == second)
        let source = try entry(preview, "connector")
        #expect(source["history"] == .string("first"))
        #expect(source["operations"]?.strings == ["agenda", "list"])
        #expect(source["resources"]?.list.first?["permissions"]?.strings == ["read"])
        #expect(source["resources"]?.list.first?["fields"]?["events"]?.strings.contains("id") == true)
        #expect(source["selected"]?.strings == selected.sorted())
        #expect(source["options"]?.list.first { $0["id"] == .string("schedule") }?["reason"] == .string("dependency"))
        #expect(try entry(preview, "view")["limited"]?.strings == ["commit"])
        #expect(try entry(preview, "widget")["status"] == .string("ready"))
        let unchanged = await w.f.service.store.snapshot()
        #expect(unchanged.components.activationChoices == nil)
        #expect(unchanged.components.activationReceipts == nil)
        #expect(unchanged.components.datasets.isEmpty && unchanged.contextRevision == before.contextRevision)

        fields["requestID"] = .id(UUID())
        fields["digest"] = preview["digest"]
        try await w.call("activate", fields)
        let committed = await w.f.service.store.snapshot()
        let id = try #require(committed.bindings?.first { $0.kind == .connector }?.id)
        #expect(committed.components.settings[id]?["operations"]?.strings == ["agenda", "list"])
        let bytes = try JSONEncoder().encode(committed.components)
        var reopened = committed
        reopened.components = try JSONDecoder().decode(ComponentWorkspace.self, from: bytes)
        let saved = try #require(reopened.components.activationChoices?.first { $0.binding == id })
        #expect(saved.selected == Set(selected))
        #expect(saved.reviewed.keys.contains("commit"))
        let repair = try input(w, state: reopened, intent: ["repair": .bool(true)])
        let result = try reopened.activationPreview(.object(repair), registry: w.registry, device: w.f.owner)
        let again = try entry(result, "connector")
        #expect(again["history"] == .string("reviewed"))
        #expect(again["operations"] == source["operations"])
        #expect(again["unchanged"] == .bool(true))
        #expect(again["resources"]?.list.first?["create"] == .bool(false))
    }

    @Test func legacyGrantNeedsReviewAndAmbiguityCannotSelectFirstSource() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        state.components.activationChoices = nil
        let first = try #require(w.connector)
        let fields = try input(w, state: state)
        let legacy = try state.activationPreview(.object(fields), registry: w.registry, device: w.f.peer)
        let connector = try entry(legacy, "connector")
        #expect(connector["history"] == .string("legacy"))
        #expect(connector["reason"] == .string("missingDataset"))
        #expect(try entry(legacy, "view")["status"] == .string("review"))
        let second = ComponentBinding(area: w.area, component: first.component, kind: .connector, entry: first.entry)
        state.bindings?.append(second)
        let ambiguous = try state.activationPreview(.object(fields), registry: w.registry, device: w.f.peer)
        #expect(try entry(ambiguous, "connector")["reason"] == .string("binding"))
        let selected = try input(w, state: state, intent: [
            "repair": .bool(true), "bindings": .object(["connector:calendar": .object([
                "id": .id(first.id), "version": .int(first.version)
            ])])
        ])
        let reviewed = try state.activationPreview(.object(selected), registry: w.registry, device: w.f.peer)
        #expect(try entry(reviewed, "connector")["binding"] == .id(first.id))
        #expect(try entry(reviewed, "connector")["status"] == .string("ready"))
        #expect(state.components.datasets.isEmpty)
    }

    @Test func noAutoSelectionOrCrossAreaWriteAndNoSilentReplacementOfInvalidChoice() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        var state = await w.f.service.store.snapshot()
        let package = try #require(state.installed?[w.installation.uuidString])
        let schema = try #require(package.definitions?["connector/calendar.json"]?["datasets"]?.list.first)
        let local = ComponentDataset(area: w.area, name: "Calendar", definition: schema, manager: w.installation)
        let foreign = ComponentDataset(area: UUID(), name: "Foreign", definition: schema, manager: w.installation)
        state.components.datasets = [local.id: local, foreign.id: foreign]
        let baseline = try input(w, state: state)
        let plan = try state.activationPreview(.object(baseline), registry: w.registry, device: w.f.peer)
        let proposed = try #require(entry(plan, "connector")["resources"]?.list.first)
        #expect(proposed["create"] == .bool(true))
        #expect(proposed["name"] != .string(local.name))
        func selection(_ id: UUID, revision: Int) throws -> CJ {
            let choice: CJ = .object(["id": .id(id), "revision": .int(revision)])
            let intent: [String:CJ] = ["datasets": .object(["calendar": .object(["calendar": choice])])]
            return .object(try input(w, state: state, intent: intent))
        }
        let inputLocal = try selection(local.id, revision: 0)
        let accepted = try state.activationPreview(inputLocal, registry: w.registry, device: w.f.peer)
        #expect(try entry(accepted, "connector")["resources"]?.list.first?["id"] == .id(local.id))
        for request in [try selection(local.id, revision: 1), try selection(foreign.id, revision: 0)] {
            #expect(throws: (any Error).self) {
                try state.activationPreview(request, registry: w.registry, device: w.f.peer)
            }
        }
        #expect(state.components.datasets.count == 2)
        #expect(state.components.activationChoices == nil)
    }

    @Test func firstExplicitRefusalSurvivesRepairWithoutCreatingAResource() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let initial = await w.f.service.store.snapshot()
        var fields = try input(w, state: initial, intent: ["operations": .object(["calendar": .array([])])])
        let plan = try await w.call("activationPreview", fields)
        #expect(try entry(plan, "connector")["status"] == .string("disabled"))
        fields["digest"] = plan["digest"]
        fields["requestID"] = .id(UUID())
        try await w.call("activate", fields)
        let saved = await w.f.service.store.snapshot()
        #expect(saved.componentMembership[w.area] == [w.installation.uuidString])
        #expect(saved.bindings?.isEmpty != false && saved.components.datasets.isEmpty)
        let repair = try input(w, state: saved, intent: ["repair": .bool(true)])
        let reviewed = try await w.call("activationPreview", repair, device: w.f.owner)
        #expect(try entry(reviewed, "connector")["status"] == .string("disabled"))
        #expect(try entry(reviewed, "connector")["selected"] == .array([]))
        #expect(reviewed["entries"]?.list.contains { $0["status"] == .string("ready") } == false)
    }

    @Test func refuseUnsupportedOrUntrustedRequestsBeforeGrantingAnything() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let state = await w.f.service.store.snapshot()
        let fields = try input(w, state: state)
        let invalid: [[String:CJ]] = [
            ["presentationVersions": .array([.int(1)])],
            ["intent": .object(["repair": .string("yes")])],
            ["intent": .object(["grants": .array([])])],
            ["intent": .object(["operations": .object(["calendar": .array([.string("delete")])])])],
            ["intent": .object(["operations": .object(["calendar": .array([.string("list"), .string("list")])])])]
        ]
        for change in invalid {
            let payload = CJ.object(fields.merging(change) { _, changed in changed })
            #expect(throws: (any Error).self) {
                try state.activationPreview(payload, registry: w.registry, device: w.f.peer)
            }
        }
        let production = ComponentRegistry(workspace: w.registry.workspace)
        #expect(throws: (any Error).self) {
            try state.activationPreview(.object(fields), registry: production, device: w.f.peer)
        }
    }
}
#endif
