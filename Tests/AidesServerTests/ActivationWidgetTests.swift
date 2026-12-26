#if DEBUG
import AidesCore
import Foundation
import Testing
@testable import AidesServer

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PILOT_PACKS"] != nil))
struct ActivationWidgetTests {
    @Test func onlyNewCardsAreInitializedAndInvalidBatchesAreAtomic() async throws {
        let w = try await LegacyCalendarFixture()
        defer { w.f.cleanup() }
        let legacy = try #require(w.widget)
        let connector = try #require(w.connector)
        var state = await w.f.service.store.snapshot()
        var added = [UUID]()
        for _ in 0..<3 {
            try state.saveBinding(.object([
                "area": .id(w.area), "installation": .id(w.installation), "kind": .string("widget"),
                "entry": .string("agenda"), "connector": .id(connector.id)
            ]), registry: w.registry, device: w.f.peer)
            added.append(try #require(state.bindings?.last?.id))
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
