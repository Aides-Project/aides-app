import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ComponentFeatureRowTests {
    private typealias JSON = ComponentJSON
    private let area = UUID()
    private let item = JSON.object(["id": .string(UUID().uuidString)])
    private let row = JSON.object(["kind": .string("connector"), "entry": .string("channel")])

    private var binding: JSON {
        row.updating("id", .string(UUID().uuidString)).updating("installation", item["id"])
            .updating("area", .string(area.uuidString)).updating("configuredEnabled", .bool(true))
            .updating("enabled", .bool(true)).updating("operations", .array([.string("browse"), .string("append")]))
    }

    @Test func savedChoicesKeepAccountsSeparateWithinOneInstallationAreaAndEntry() {
        let one = binding
        let two = binding.updating("projects", .array([]))
        let all = [
            one, two, binding.updating("installation", .string(UUID().uuidString)),
            binding.updating("area", .string(UUID().uuidString)), binding.updating("entry", .string("search")),
            binding.updating("kind", .string("view")), binding.updating("projects", .array([.string(UUID().uuidString)])),
            binding.updating("projects", .string("malformed"))
        ]
        #expect(ComponentSavedFeature.bindings(in: all, item: item, area: area, row: row) == [one, two])
        #expect(ComponentSavedFeature.bindings(in: all, item: item, area: nil, row: row).isEmpty)
    }

    @Test func missingProjectionDoesNotImplyAChoice() {
        let unbound = ComponentSavedFeature(binding: nil)
        #expect(unbound.selected() == nil)
        #expect(unbound.selected(operation: "browse") == nil)
        #expect(unbound.note == nil)
        for enabled in [true, false] {
            let legacy = binding.updating("enabled", .bool(enabled)).updating("configuredEnabled", nil)
            #expect(ComponentSavedFeature(binding: legacy).selected() == nil)
        }
        let invalid: [JSON?] = [nil, .string("browse"), .array([.bool(false)])]
        for ops in invalid {
            let incomplete = ComponentSavedFeature(binding: binding.updating("operations", ops))
            #expect(incomplete.selected(operation: "browse") == nil)
        }
    }

    @Test func effectiveRestrictionsNeverRewriteSavedChoices() {
        let saved = ComponentSavedFeature(binding: binding.updating("availableOperations", .array([.string("browse")])))
        #expect(saved.selected(operation: "browse") == true)
        #expect(saved.operationNote("browse") == nil)
        #expect(saved.selected(operation: "append") == true)
        #expect(saved.operationNote("append") == ccText("Selected, currently unavailable", "已选，暂不可用"))
        #expect(saved.selected(operation: "remove") == false)
        #expect(saved.operationNote("remove") == nil)

        let restricted = ComponentSavedFeature(binding: binding.updating("enabled", .bool(false)))
        #expect(restricted.selected(operation: "append") == true)
        #expect(restricted.note == ccText("Selected, currently unavailable", "已选，暂不可用"))
        #expect(restricted.operationNote("append") == nil)
        let off = ComponentSavedFeature(binding: binding.updating("configuredEnabled", .bool(false)))
        #expect(off.selected(operation: "browse") == false)
        #expect(off.note == nil)
    }
}
