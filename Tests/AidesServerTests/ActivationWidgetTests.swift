#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

private final class ActivationWidgetBundle: NSObject {}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ActivationWidgetTests {
    @Test func pairedReadersCanOnlyLoadTheAgendaAfterPlacement() async throws {
        let w = try await LegacyCalendarFixture(joined: false)
        defer { w.f.cleanup() }
        let initial = try await w.call("catalog", ["area": .id(w.area)])
        let package = try #require(initial["installations"]?.list.first { $0["id"] == .id(w.installation) })
        var request: [String: CJ] = [
            "activationVersion": .int(1), "workspaceID": try #require(initial["workspaceID"]),
            "area": .id(w.area), "installation": .id(w.installation),
            "generation": try #require(package["generation"]), "version": .string("1.3.0"),
            "presentationVersions": .array(NativePresentation.supported.map(CJ.int)), "intent": .object([:])
        ]
        let preview = try await w.call("activationPreview", request)
        request["digest"] = .string(try #require(preview["digest"]?.stringValue))
        request["requestID"] = .id(UUID())
        try await w.call("activate", request)
        let ready = await w.f.service.store.snapshot()
        let card = try #require(ready.bindings?.first { $0.kind == .widget })
        let revision = try #require(ready.components.widgetRevision)
        let page: [String: CJ] = ["area": .id(w.area), "binding": .id(card.id), "version": .int(card.version),
                                  "presentationVersion": .int(4)]
        // The agenda is JavaScript. Under XCTest the test bundle, not the
        // process running it, sits beside the packaged component runner.
        let runner = Bundle(for: ActivationWidgetBundle.self).bundleURL
            .deletingLastPathComponent().appending(path: "AidesComponentRunner")
        try #require(FileManager.default.isExecutableFile(atPath: runner.path))
        func read(_ device: UUID) async throws -> CJ {
            var fields = page
            fields["action"] = .string("invoke")
            fields["revision"] = ready.contextRevision.map(CJ.int)
            fields["hostCapabilities"] = HostCapability.advertisement
            fields["requestID"] = .id(UUID())
            fields["operation"] = .string("agenda")
            fields["source"] = .string("week")
            fields["readOnly"] = .bool(true)
            fields["input"] = .object([:])
            return try await w.f.service.invokePage(.object(fields), device: device,
                                                    delivery: ComponentDelivery(testRunnerURL: runner))
        }
        let member = try #require(ready.widgetLayoutMembers(area: w.area).first { $0.binding == card.id })
        let workspaceID = try #require(ready.workspaceID)
        func edit(_ revision: Int, hidden: Bool) -> [String: CJ] {
            ["area": .id(w.area), "widgetRevision": .int(revision), "areaRevision": .int(revision),
             "layoutVersion": .int(3), "requestID": .id(UUID()), "columns": .int(4), "workspaceID": .id(workspaceID),
             "items": .array([.object([
                "id": .string(member.id), "binding": .id(card.id), "version": .int(card.version),
                "hidden": .bool(hidden), "generation": .id(member.generation), "row": .int(0), "column": .int(0),
                "size": .string(member.size.rawValue)
            ])])]
        }
        for device in [w.f.peer, w.f.owner] {
            let catalog = try await w.call("catalog", ["area": .id(w.area)], device: device)
            let item = try #require(catalog["bindings"]?.list.first { $0["id"] == .id(card.id) })
            #expect(item["enabled"] == .bool(true))
            #expect(item["widgetLayout"]?["hidden"] == .bool(true))
            await #expect(throws: (any Error).self) { try await w.call("page", page, device: device) }
            await #expect(throws: ComponentAdapterError.denied) { try await read(device) }
        }
        try await w.call("widgetLayout", edit(revision, hidden: false), device: w.f.owner)
        await #expect(throws: (any Error).self) { try await w.call("widgetLayout", edit(revision, hidden: true)) }
        let visible = try await w.call("page", page)
        #expect(visible["page"]?["target"] == .string("calendar"))
        let result = try await read(w.f.peer)
        #expect(result["data"]?["items"] == .array([]))

        try await w.call("widgetLayout", edit(revision + 1, hidden: true))
        await #expect(throws: ComponentAdapterError.denied) { try await read(w.f.owner) }
        let final = await w.f.service.store.snapshot()
        #expect(final.components.widgetRevision == revision + 2)
        #expect(final.components.widgetLayout?[card.id]?["name"] == .string(""))
        #expect(final.contextRevision == ready.contextRevision)
        #expect(final.components.settings == ready.components.settings)
        #expect(try CJ.encoding(final.bindings) == CJ.encoding(ready.bindings))
    }

    @Test func onlyNewCardsAreInitializedAndInvalidBatchesAreAtomic() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let legacy = try #require(w.widget)
        let connector = try #require(w.connector)
        var state = await w.f.service.store.snapshot()
        var added = [UUID]()
        for _ in 0..<3 {
            let id = try state.saveBinding(.object([
                "area": .id(w.area), "installation": .id(w.installation), "kind": .string("widget"),
                "entry": .string("agenda"), "connector": .id(connector.id)
            ]), registry: w.registry, device: w.f.peer)
            added.append(id)
        }
        let old = CJ.object(["hidden": .bool(false), "name": .string("My agenda"),
                             "size": .string("small"), "order": .int(7)])
        state.components.widgetLayout = [added[0]: old]
        state.components.widgetRevision = 7
        let baseline = state
        try state.initializeActivationWidgets([])
        for invalid in [added[0], added[1], connector.id, UUID()] {
            #expect(throws: (any Error).self) {
                try state.initializeActivationWidgets([added[1], invalid])
            }
        }
        #expect(state.components.widgetRevision == 7)
        #expect(state.components.widgetLayout == baseline.components.widgetLayout)
        try state.initializeActivationWidgets([added[1], added[2]])
        #expect(state.components.widgetRevision == 8)
        #expect(state.components.widgetLayout?[legacy.id] == nil)
        #expect(state.components.widgetLayout?[added[0]] == old)
        for id in added.dropFirst() {
            #expect(state.components.widgetLayout?[id]?["hidden"] == .bool(true))
        }
        #expect(state.components.settings == baseline.components.settings)
        #expect(state.app.revision == baseline.app.revision)
        #expect(state.contextRevision == baseline.contextRevision)
        #expect(try CJ.encoding(state.bindings) == CJ.encoding(baseline.bindings))

        var stale = baseline
        try stale.bind(connector)
        #expect(throws: (any Error).self) { try stale.initializeActivationWidgets([added[1]]) }
        #expect(stale.components.widgetLayout == baseline.components.widgetLayout)
        #expect(stale.components.widgetRevision == 7)
        var exhausted = baseline
        exhausted.components.widgetRevision = .max
        #expect(throws: (any Error).self) { try exhausted.initializeActivationWidgets([added[1]]) }
        #expect(exhausted.components.widgetLayout == baseline.components.widgetLayout)
    }
}
#endif
