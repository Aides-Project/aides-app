#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

/// The same paired, hostless workspace and archived Calendar release as
/// LegacyCalendarSyncTests. Exercise the public gateway, not planner internals.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ComponentActivationContractTests {
    private let operations: Set<String> = ["list", "commit", "agenda", "schedule"]

    private func request(_ w: LegacyCalendarFixture, intent: CJ = .object([:])) async throws -> [String:CJ] {
        let catalog = try await w.call("catalog", ["area": .id(w.area)])
        let package = try #require(catalog["installations"]?.list.first { $0["id"] == .id(w.installation) })
        return [
            "activationVersion": .int(1), "workspaceID": try #require(catalog["workspaceID"]),
            "area": .id(w.area), "installation": .id(w.installation),
            "generation": try #require(package["generation"]), "version": try #require(package["manifest"]?["version"]),
            "revision": try #require(catalog["revision"]), "hostCapabilities": HostCapability.advertisement,
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": intent
        ]
    }

    private func confirmation(_ fields: [String:CJ], preview: CJ) throws -> [String:CJ] {
        var commit = fields
        let digest = try #require(preview["digest"]?.stringValue)
        try #require(!digest.isEmpty)
        commit["digest"] = .string(digest)
        commit["requestID"] = .id(UUID())
        return commit
    }

    @Test func legacyJoinAndEmptyOperationsDoNotConferAccess() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let fields = try await request(w)
        try await w.call("join", fields.filter {
            ["workspaceID", "area", "installation", "generation", "revision"].contains($0.key)
        })
        let joined = await w.f.service.store.snapshot()
        #expect(joined.componentMembership[w.area] == [w.installation.uuidString])
        #expect(joined.bindings?.isEmpty != false && joined.components.datasets.isEmpty)

        // Prior manual BindingDraft defaults. Enabled is independent of access.
        try await w.call("bind", ["binding": .object([
            "area": .id(w.area), "installation": .id(w.installation), "kind": .string("connector"),
            "entry": .string("calendar"), "enabled": .bool(true), "eligible": .bool(false),
            "operations": .array([]), "resources": .array([]), "configuration": .object([:])
        ])])
        let state = await w.f.service.store.snapshot()
        let binding = try #require(state.bindings?.first)
        #expect(binding.enabled && !binding.eligible)
        #expect(state.components.settings[binding.id]?["operations"] == .array([]))
        #expect(state.components.datasets.isEmpty && state.bindings?.count == 1)
        let execution = CJ.object(["action": .string("list"), "slot": .string("calendar"), "collection": .string("events")])
        #expect(throws: ComponentAdapterError.denied) { try state.storageAccess(binding, execution: execution) }
    }

    @Test func firstReviewIsReadOnlyAndCommitCreatesOneUsableCalendar() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let catalog = try await w.call("catalog")
        #expect(catalog["activationVersion"] == .int(1))
        let fields = try await request(w)
        let before = await w.f.service.store.snapshot()
        let preview = try await w.call("activationPreview", fields)
        #expect(preview["revision"] == fields["revision"])
        #expect(preview["activationVersion"] == .int(1))
        let entries = try #require(preview["entries"]?.arrayValue)
        let keys = entries.map { ($0["kind"]?.text ?? "") + ":" + ($0["entry"]?.text ?? "") }
        #expect(keys.sorted() == ["connector:calendar", "skill:agenda", "view:calendar", "widget:agenda"])
        #expect(entries.allSatisfy { $0["status"] == .string("ready") })
        let source = try #require(entries.first { $0["kind"] == .string("connector") })
        #expect(Set(source["operations"]?.strings ?? []) == operations)
        let reviewed = await w.f.service.store.snapshot()
        #expect(reviewed.contextRevision == before.contextRevision)
        #expect(reviewed.components.widgetRevision == before.components.widgetRevision)
        #expect(reviewed.componentMembership.isEmpty && reviewed.bindings?.isEmpty != false)
        #expect(reviewed.components.datasets.isEmpty && reviewed.components.settings.isEmpty)
        #expect(reviewed.components.rules.isEmpty && reviewed.components.connections.isEmpty)

        let commit = try confirmation(fields, preview: preview)
        let result = try await w.call("activate", commit)
        let receipt = try await w.call("activationReceipt", commit)
        #expect(receipt == result)
        #expect(result["requestID"] == commit["requestID"])
        let state = await w.f.service.store.snapshot()
        #expect(state.contextRevision == (before.contextRevision ?? 0) + 1)
        #expect(result["revision"]?.intValue == state.contextRevision)
        #expect(state.components.widgetRevision == (before.components.widgetRevision ?? 0) + 1)
        let card = try #require(state.bindings?.first { $0.kind == .widget })
        #expect(state.components.widgetLayout?[card.id]?["hidden"] == .bool(true))
        try await verifyReady(w, state)
    }

    @Test func explicitRepairPreservesUnpositionedLegacyCardAndSource() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let source = try #require(w.connector)
        let card = try #require(w.widget)
        let before = await w.f.service.store.snapshot()
        #expect(before.devices?.host == nil && before.components.datasets.isEmpty)
        #expect(before.components.widgetLayout?[card.id] == nil)
        let fields = try await request(w, intent: .object(["repair": .bool(true)]))
        let preview = try await w.call("activationPreview", fields)
        let reviewed = await w.f.service.store.snapshot()
        #expect(reviewed.components.settings == before.components.settings)
        #expect(reviewed.components.datasets.isEmpty && reviewed.contextRevision == before.contextRevision)
        let commit = try confirmation(fields, preview: preview)
        let result = try await w.call("activate", commit)
        let repeated = try await w.call("activate", commit)
        #expect(result == repeated)
        let state = await w.f.service.store.snapshot()
        #expect(state.contextRevision == (before.contextRevision ?? 0) + 1)
        #expect(state.components.widgetLayout == before.components.widgetLayout)
        #expect(state.components.widgetRevision == before.components.widgetRevision)
        #expect(try state.activeBinding(source.id).version == source.version + 1)
        #expect(try state.activeBinding(card.id).version == card.version + 1)
        #expect(state.components.settings[source.id]?["timeZone"] == .string("UTC"))
        try await verifyReady(w, state)
    }

    @Test func previewCannotMoveToAnotherInstallationOrPrincipal() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let root = try #require(ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"])
        let file = URL(fileURLWithPath: root).appending(path: "comp-calendar/dist/calendar-1.3.0.zip")
        let data = try Data(contentsOf: file)
        let second = try await w.call("install", ["zip": .string(data.base64EncodedString())])
        let other = try second.identifier("installation")
        #expect(other != w.installation)
        let fields = try await request(w)
        let preview = try await w.call("activationPreview", fields)
        let commit = try confirmation(fields, preview: preview)
        let before = await w.f.service.store.snapshot()
        let changes: [[String:CJ]] = [
            ["installation": .id(other), "generation": try #require(second["generation"])],
            ["generation": .id(UUID())], ["version": .string("1.5.0")], ["revision": .int(0)],
            ["workspaceID": .id(UUID())], ["area": .id(UUID())], ["installation": .string("calendar")]
        ]
        for change in changes {
            let invalid = commit.merging(change) { _, replacement in replacement }
            await #expect(throws: (any Error).self) { try await w.call("activate", invalid) }
        }
        await #expect(throws: (any Error).self) { try await w.call("activate", commit, device: w.f.owner) }
        let rejected = await w.f.service.store.snapshot()
        #expect(rejected.contextRevision == before.contextRevision)
        #expect(rejected.componentMembership.isEmpty && rejected.components.datasets.isEmpty)
        #expect(rejected.bindings?.isEmpty != false)
        try await w.call("activate", commit)
        await #expect(throws: (any Error).self) { try await w.call("activationReceipt", commit, device: w.f.owner) }
        let state = await w.f.service.store.snapshot()
        #expect(state.installed?.count == 2)
        try await verifyReady(w, state)
    }

    private func verifyReady(_ w: LegacyCalendarFixture, _ state: ServerState) async throws {
        #expect(state.devices?.host == nil)
        #expect(state.componentMembership[w.area] == [w.installation.uuidString])
        #expect(state.components.rules.isEmpty && state.components.connections.isEmpty)
        #expect(state.components.datasets.count == 1)
        let dataset = try #require(state.components.datasets.values.first)
        #expect(dataset.area == w.area && dataset.manager == w.installation)
        #expect(dataset.definition["id"] == .string("calendar") && dataset.definition["version"] == .int(2))
        #expect(dataset.records.values.allSatisfy { $0.isEmpty })
        let bindings = try #require(state.bindings)
        #expect(bindings.count == 4)
        #expect(bindings.allSatisfy {
            $0.enabled && $0.area == w.area && $0.component == w.installation.uuidString && $0.projects.isEmpty
        })
        let source = try #require(bindings.first { $0.kind == .connector && $0.entry == "calendar" })
        let view = try #require(bindings.first { $0.kind == .view && $0.entry == "calendar" })
        let card = try #require(bindings.first { $0.kind == .widget && $0.entry == "agenda" })
        let skill = try #require(bindings.first { $0.kind == .skill && $0.entry == "agenda" })
        #expect(skill.manual)
        for page in [view, card] {
            let current = try state.pageConnector(page)
            #expect(current.id == source.id && current.version == source.version)
        }
        let settings = try #require(state.components.settings[source.id])
        #expect(Set(settings["operations"]?.strings ?? []) == operations)
        let slot = try #require(settings["slots"]?["calendar"])
        #expect(slot["dataset"] == .id(dataset.id))
        #expect(Set(slot["permissions"]?.strings ?? []) == Set(["read", "manage"]))
        for action in ["list", "commit"] {
            let execution = CJ.object(["action": .string(action), "collection": .string("events"), "slot": .string("calendar")])
            #expect(try state.storageAccess(source, execution: execution).dataset.id == dataset.id)
        }
        for device in [w.f.peer, w.f.owner] {
            let catalog = try await w.call("catalog", ["area": .id(w.area)], device: device)
            #expect(catalog["revision"]?.intValue == state.contextRevision)
            #expect(catalog["datasets"]?.list.first?["id"] == .id(dataset.id))
            let visible = try #require(catalog["bindings"]?.list)
            #expect(Set(visible.compactMap { $0["id"]?.uuid }) == Set(bindings.map(\.id)))
            #expect(visible.allSatisfy { $0["enabled"] == .bool(true) })
        }
    }
}
#endif
