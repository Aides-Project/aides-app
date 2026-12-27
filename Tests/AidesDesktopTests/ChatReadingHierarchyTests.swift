import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatReadingHierarchyTests {
    @Test func onlyDuplicateDestinationsNeedAnIdentifier() {
        func dataset(_ first: String) -> ComponentJSON {
            .object(["id": .string(first + "-1010-1010-1010-101010101010"), "name": .string("A · B")])
        }
        let a = dataset("00000001")
        let b = dataset("00000002")
        let c = dataset("00000001").updating("id", .string("00000001-2010-1010-1010-101010101010"))
        #expect(ComponentClient.selectionDatasetName(a, namesakes: [a]) == "A · B")
        #expect(ComponentClient.selectionDatasetName(a, namesakes: [a, b]) == "A · B (00000001)")
        #expect(ComponentClient.selectionDatasetName(a, namesakes: [a, b, c]) == "A · B (00000001-1)")
    }

    @Test func hostRestrictionsOverrideStaleEnabledFlagsForSelectionAndChatPages() async throws {
        let fixture = SelectionGrantTests.Fixture()
        let catalog = try fixture.catalog()
        let item = try #require(catalog.items("installations").first)
        let member = item.updating("pausedComponentAreas", .array([]))
        let paused = item.updating("pausedComponentAreas", .array([.string(fixture.area.uuidString)]))
        let legacy = catalog.updating("componentPause", .number(1))
        let allowed = legacy.updating("installations", .array([member]))
        let cases = [
            (allowed, true),
            (legacy, false), // Old host claims a projection but omits this member’s status.
            (allowed.updating("areaEnabled", .bool(false)), false),
            (legacy.updating("installations", .array([paused])), false),
            (catalog.updating("componentsAlwaysOn", .number(1)), true)
        ]
        for (current, accessible) in cases {
            let client = ComponentClient(area: fixture.area) { request in
                #expect(request["action"] == .string("catalog"))
                return current
            }
            await client.refresh()
            #expect(!client.selectionTargets(.flashcards).isEmpty == accessible)
            #expect(!client.chatViews().isEmpty == accessible)
        }
    }
}
