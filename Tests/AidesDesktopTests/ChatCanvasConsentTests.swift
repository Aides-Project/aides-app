import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatCanvasConsentTests {
    @Test func restoredSummaryRequiresTheSameCSVVersionAndBinding() throws {
        let id = UUID(), binding = UUID()
        func option(_ connection: UUID?, version: Int? = 1, label: String = "Summary.csv") -> TurnOption {
            TurnOption(id, .reference, label, "", eligible: true, version: version, canvasBindingID: connection)
        }
        let item = option(binding)
        var selection = TurnSelection(revision: 4)
        selection.documents = [id]
        selection.approved = [id]
        let ordinary = try JSONEncoder().encode(selection)
        #expect(!String(decoding: ordinary, as: UTF8.self).contains("canvasSummary"))
        #expect(selection.acceptsCanvas(in: [item]))
        #expect(selection.scopedCanvasSummary == nil)

        selection.canvasSummary = .init(documentID: id, version: 1, bindingID: binding)
        #expect(selection.canvasSummary?.allowExport == false)
        for export in [false, true] {
            selection.canvasSummary?.allowExport = export
            let saved = try JSONEncoder().encode(selection)
            let restored = try JSONDecoder().decode(TurnSelection.self, from: saved)
            #expect(restored.scopedCanvasSummary == selection.canvasSummary)
            #expect(restored.acceptsCanvas(in: [item]))
            let other = TurnOption(UUID(), .reference, item.label, "", eligible: true,
                                   version: 1, canvasBindingID: binding)
            for invalid in [other, option(nil), option(UUID()), option(binding, version: nil),
                            option(binding, version: 2), option(binding, label: "Summary.md")] {
                #expect(!restored.acceptsCanvas(in: [invalid]))
            }
            #expect(restored.canvasSummary?.allowExport == export)
            var removed = restored
            removed.remove(id)
            #expect(removed.canvasSummary == nil)
            #expect(removed.approved.isEmpty && removed.documents.isEmpty)
        }
        selection.lookup = true
        #expect(!selection.acceptsCanvas(in: [item]))
        selection.lookup = false
        selection.reference = UUID()
        #expect(!selection.acceptsCanvas(in: [item]))
        selection.reference = nil
        selection.approved = []
        #expect(!selection.acceptsCanvas(in: [item]))
        selection.approved = [id]
        selection.documents.append(UUID())
        #expect(!selection.acceptsCanvas(in: [item]))
    }
}
