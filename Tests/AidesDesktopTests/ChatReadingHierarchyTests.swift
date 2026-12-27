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

    @Test func pausedSelectionAndChatPagesCannotBeOfferedEvenWithAStaleEnabledFlag() async throws {
        let fixture = SelectionGrantTests.Fixture()
        let catalog = try fixture.catalog()
        let item = try #require(catalog.items("installations").first)
        let paused = item.updating("pausedComponentAreas", .array([.string(fixture.area.uuidString)]))
        for isPaused in [false, true] {
            let current = catalog.updating("componentPause", .number(1))
                .updating("installations", .array([isPaused ? paused : item]))
            let client = ComponentClient(area: fixture.area) { _ in current }
            await client.refresh()
            #expect(client.selectionTargets(.flashcards).isEmpty == isPaused)
            #expect(client.chatViews().isEmpty == isPaused)
        }
    }
}
