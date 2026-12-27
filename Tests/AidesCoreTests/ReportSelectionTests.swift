import AidesCore
import Foundation
import Testing

struct ReportSelectionTests {
    @Test func displayConsentIsIndependentFromModelConsent() throws {
        let widget = UUID()
        let csv = UUID()
        var selection = TurnSelection(revision: 12)
        let old = try AppJSON.decoder().decode(TurnSelection.self, from: AppJSON.encoder().encode(selection))
        #expect(old.analysisConnector == nil && old.reportCanvas == nil)
        selection.analysisConnector = widget
        #expect(selection.acceptsReport(local: true))
        #expect(!selection.acceptsReport(local: false))
        selection.reportCanvas = .init(documentID: csv, version: 4, bindingID: UUID())
        #expect(!selection.acceptsReport(local: true))
        selection.documents = [csv, UUID()]
        selection.approved = selection.documents
        selection.analysisDocuments = selection.documents
        #expect(selection.acceptsAnalysis(local: true))
        #expect(!selection.acceptsAnalysis(local: false))
        selection.approved.append(widget)
        #expect(!selection.acceptsAnalysis(local: true))
        selection.approved = selection.documents
        selection.lookup = true
        #expect(!selection.acceptsReport(local: true))
        #expect(!selection.acceptsAnalysis(local: false))
        selection.lookup = false
        selection.canvasSummary = selection.reportCanvas
        #expect(selection.scopedCanvasSummary == nil)
        #expect(!selection.acceptsReport(local: true))
        selection.canvasSummary = nil
        selection.documents.reverse()
        #expect(!selection.acceptsAnalysis(local: true))
        selection.analysisDocuments = nil
        selection.reference = UUID()
        #expect(!selection.acceptsReport(local: true))
    }
}
