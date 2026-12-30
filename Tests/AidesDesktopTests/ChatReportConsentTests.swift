import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatReportConsentTests {
    private let csv = TurnOption(UUID(), .reference, "Week.CSV", "", eligible: true,
                                 version: 2, canvasBindingID: UUID())
    private let note = TurnOption(UUID(), .reference, "Reading.md", "", eligible: true, version: 4)
    private let widget = TurnOption(UUID(), .progress, "Books", "", eligible: false)

    private var options: ContextOptions {
        ContextOptions(revision: 3, items: [widget, note, csv], supportsDocumentAnalysis: true,
                       supportsReportCanvas: true, analysisWidgets: [widget])
    }

    private func restored(_ selection: TurnSelection) throws -> TurnSelection {
        try JSONDecoder().decode(TurnSelection.self, from: JSONEncoder().encode(selection))
    }

    @Test func widgetNeedsItsOwnOfferEvenWithAnIdenticalToolID() throws {
        var saved = TurnSelection(revision: options.revision)
        saved.analysisConnector = widget.id
        let selection = try restored(saved)
        #expect(selection.hasReportChoices)
        #expect(selection.approved.isEmpty && selection.documents.isEmpty)
        #expect(selection.analysisConnector == widget.id)
        #expect(selection.acceptsReport(in: options, local: true))
        #expect(!selection.acceptsReport(in: options, local: false))
        let legacy = ContextOptions(revision: options.revision, items: [widget])
        #expect(!selection.acceptsReport(in: legacy, local: true))
        for invalid in [TurnOption(UUID(), .progress, "Books", "", eligible: true),
                        TurnOption(widget.id, .progress, " ", "", eligible: false),
                        TurnOption(widget.id, .reference, "Books", "", eligible: true)] {
            let changed = ContextOptions(revision: options.revision, items: [widget], analysisWidgets: [invalid])
            #expect(!selection.acceptsReport(in: changed, local: true))
        }
        var copy = selection
        copy.approved = [widget.id]
        #expect(!copy.acceptsReport(in: options, local: true))
        copy = selection
        copy.remove(widget.id)
        #expect(!copy.hasReportChoices)
    }

    @Test func restoredProjectionPreservesItsPurposeAndExportPermission() throws {
        let binding = try #require(csv.canvasBindingID)
        var saved = TurnSelection(revision: options.revision)
        saved.reportCanvas = .init(documentID: csv.id, version: 2, bindingID: binding)
        #expect(!saved.acceptsReport(in: options, local: true))
        saved.documents = [csv.id]
        saved.approved = saved.documents
        let limited = try restored(saved)
        #expect(limited.reportCanvas?.allowExport == false)
        #expect(limited.canvasSummary == nil)
        #expect(limited.acceptsReport(in: options, local: true))
        saved.reportCanvas?.allowExport = true
        let granted = try restored(saved)
        #expect(granted.reportCanvas?.allowExport == true)
        #expect(granted.acceptsReport(in: options, local: true))
        #expect(!granted.acceptsReport(in: options, local: false))
        let legacy = ContextOptions(revision: options.revision, items: options.items)
        #expect(!granted.acceptsReport(in: legacy, local: true))
        for (connection, version) in [(UUID(), 2), (binding, 3)] {
            let changed = TurnOption(csv.id, .reference, csv.label, "", eligible: true,
                                     version: version, canvasBindingID: connection)
            let stale = ContextOptions(revision: options.revision, items: [changed], supportsReportCanvas: true)
            #expect(!granted.acceptsReport(in: stale, local: true))
        }
        var conflict = granted
        conflict.canvasSummary = granted.reportCanvas
        #expect(!conflict.acceptsCanvas(in: options.items))
        #expect(!conflict.acceptsReport(in: options, local: true))
        conflict = granted
        conflict.analysisConnector = binding
        #expect(!conflict.acceptsReport(local: true))
    }

    @Test func widgetDoesNotAuthorizeExtraDocumentsOrOtherTools() throws {
        var saved = TurnSelection(revision: options.revision)
        saved.analysisConnector = widget.id
        saved.documents = [csv.id, note.id]
        saved.approved = saved.documents
        var selection = try restored(saved)
        #expect(selection.acceptsReport(in: options, local: true))
        selection.approved.removeLast()
        #expect(!selection.acceptsReport(in: options, local: true))
        selection.documents.append(UUID())
        selection.approved = selection.documents
        #expect(!selection.acceptsReport(in: options, local: true))
        selection = saved
        selection.lookup = true
        #expect(!selection.acceptsReport(in: options, local: true))
    }

    @Test func restoredSubmissionRechecksBothPurposesAndDocumentOrdering() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        let binding = try #require(csv.canvasBindingID)
        var saved = target.initialSelection(options.revision)
        saved.documents = [csv.id, note.id]
        saved.approved = saved.documents
        saved.analysisDocuments = saved.documents
        saved.reportCanvas = .init(documentID: csv.id, version: 2, bindingID: binding)
        saved.analysisConnector = widget.id
        let turn = try restored(saved)
        #expect(turn.analysisDocuments == [csv.id, note.id])
        #expect(target.accepts(turn, in: options))
        let noWidget = ContextOptions(revision: options.revision, items: options.items,
            supportsDocumentAnalysis: true, supportsReportCanvas: true)
        #expect(!target.accepts(turn, in: noWidget))
        let noProjection = ContextOptions(revision: options.revision, items: options.items,
            supportsDocumentAnalysis: true, analysisWidgets: [widget])
        #expect(!target.accepts(turn, in: noProjection))
        var changed = turn
        changed.documents.reverse()
        #expect(!target.accepts(changed, in: options))
        changed = turn
        changed.revision += 1
        #expect(!target.accepts(changed, in: options))
        changed = turn
        changed.record = UUID()
        #expect(!target.accepts(changed, in: options))
        changed = turn
        changed.remove(csv.id)
        #expect(changed.analysisDocuments == nil && changed.reportCanvas == nil)
        #expect(changed.analysisConnector == widget.id)
        #expect(changed.documents == [note.id] && changed.approved == [note.id])
        #expect(target.accepts(changed, in: options))
    }
}
