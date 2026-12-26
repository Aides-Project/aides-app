import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatCanvasConsentTests {
    @Test func reviewTargetsOnlyTheSameDocumentAndBinding() throws {
        let id = UUID(), binding = UUID()
        func option(_ connection: UUID?, version: Int = 1) -> TurnOption {
            TurnOption(id, .reference, "Summary.csv", "", eligible: true, version: version, canvasBindingID: connection)
        }
        let item = option(binding)
        var selection = TurnSelection(revision: 4)
        selection.includeLocal(item)
        #expect(selection.canvasSummary == nil)
        #expect(option(nil).canvasChoice == nil)
        let original = try JSONEncoder().encode(selection)
        #expect(!String(decoding: original, as: UTF8.self).contains("canvasSummary"))
        let consent = try #require(item.canvasChoice)
        selection.canvasSummary = consent
        #expect(selection.canvasSummary?.allowExport == false)
        selection.canvasSummary?.allowExport = true
        #expect(selection.acceptsCanvas(in: [item]))
        #expect(!selection.acceptsCanvas(in: [option(nil)]))
        #expect(!selection.acceptsCanvas(in: [option(UUID())]))
        #expect(!selection.acceptsCanvas(in: [option(binding, version: 2)]))
        selection.lookup = true
        #expect(!selection.acceptsCanvas(in: [item]))
        selection.lookup = false
        selection.reference = UUID()
        #expect(!selection.acceptsCanvas(in: [item]))
        selection.reference = nil
        selection.remove(id)
        #expect(selection.canvasSummary == nil && !selection.hasChoices)
    }
}
