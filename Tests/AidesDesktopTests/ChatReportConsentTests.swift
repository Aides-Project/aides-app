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

    @Test func widgetIsASeparateChoiceEvenWithAnIdenticalToolID() throws {
        let empty = TurnSelection(revision: options.revision)
        let selection = try #require(empty.choosingWidget(widget.id, in: options, local: true))
        #expect(selection.hasChoices)
        #expect(selection.approved.isEmpty && selection.chips(in: options.items).isEmpty)
        #expect(selection.analysisConnector == widget.id)
        #expect(!selection.acceptsReport(in: options, local: false))
        let legacy = ContextOptions(revision: options.revision, items: [widget])
        #expect(!selection.acceptsReport(in: legacy, local: true))
        #expect(empty.choosingWidget(widget.id, in: legacy, local: true) == nil)
        #expect(empty.choosingWidget(UUID(), in: options, local: true) == nil)
        #expect(empty.choosingWidget(widget.id, in: options, local: false) == nil)
        var copy = selection
        copy.includeLocal(widget)
        #expect(!copy.acceptsReport(in: options, local: true))
        copy = selection
        copy.remove(widget.id)
        #expect(!copy.hasChoices)
        let removed = try #require(selection.choosingWidget(nil, in: options, local: true))
        #expect(!removed.hasChoices)
    }

    @Test func canvasRequiresReviewedCurrentLocalSourceAndSeparateExport() throws {
        var source = try #require(csv.canvasChoice)
        source.allowExport = true
        var turn = TurnSelection(revision: options.revision)
        #expect(turn.addingReportCanvas(source, reviewed: true, in: options, local: true) == nil)
        turn.includeLocal(csv)
        #expect(turn.addingReportCanvas(source, reviewed: false, in: options, local: true) == nil)
        #expect(turn.addingReportCanvas(source, reviewed: true, in: options, local: false) == nil)
        let legacy = ContextOptions(revision: options.revision, items: options.items)
        #expect(turn.addingReportCanvas(source, reviewed: true, in: legacy, local: true) == nil)
        var granted = try #require(turn.addingReportCanvas(source, reviewed: true, in: options, local: true))
        #expect(granted.reportCanvas?.allowExport == false)
        #expect(granted.canvasSummary == nil)
        granted.reportCanvas?.allowExport = true
        #expect(granted.acceptsReport(in: options, local: true))
        for (binding, version) in [(UUID(), 2), (source.bindingID, 3)] {
            let changed = TurnOption(csv.id, .reference, csv.label, "", eligible: true,
                                     version: version, canvasBindingID: binding)
            let stale = ContextOptions(revision: options.revision, items: [changed], supportsReportCanvas: true)
            #expect(!granted.acceptsReport(in: stale, local: true))
        }
        turn.canvasSummary = source
        #expect(turn.acceptsCanvas(in: options.items))
        #expect(turn.addingReportCanvas(source, reviewed: true, in: options, local: true) == nil)
        #expect(turn.choosingWidget(widget.id, in: options, local: true) == nil)
        granted.remove(csv.id)
        #expect(granted.reportCanvas == nil && !granted.hasChoices)
    }

    @Test func widgetSelectionKeepsApprovedDocumentsRemovableButCannotGrantATool() throws {
        let empty = TurnSelection(revision: options.revision)
        var turn = try #require(empty.choosingWidget(widget.id, in: options, local: true))
        #expect(!widget.canChoose(local: true, preview: nil, selection: turn))
        #expect(csv.canChoose(local: true, preview: nil, selection: turn))
        turn.includeLocal(csv)
        turn.includeLocal(note)
        let third = TurnOption(UUID(), .reference, "Extra.md", "", eligible: true)
        #expect(!third.canChoose(local: true, preview: nil, selection: turn))
        #expect(!third.canChoose(local: false, preview: "preview", selection: turn))
        #expect(csv.canChoose(local: true, preview: nil, selection: turn))
        turn.remove(csv.id)
        #expect(third.canChoose(local: true, preview: nil, selection: turn))
        turn.remove(widget.id)
        #expect(widget.canChoose(local: true, preview: nil, selection: turn))
        #expect(turn.approved == [note.id])
    }

    @Test func reviewAndSendRequireBothPurposesAndKeepDocumentOrdering() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        var turn = target.initialSelection(options.revision)
        turn.includeLocal(csv)
        turn.includeLocal(note)
        turn.analysisDocuments = turn.documents
        let source = try #require(csv.canvasChoice)
        turn = try #require(turn.addingReportCanvas(source, reviewed: true, in: options, local: true))
        turn = try #require(turn.choosingWidget(widget.id, in: options, local: true))
        #expect(turn.chips(in: options.items).map(\.id) == [csv.id, note.id])
        #expect(turn.approved == [csv.id, note.id])
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = options
        #expect(sources.checked(turn, for: target, in: workspace.state))
        sources.options = ContextOptions(revision: options.revision, items: options.items,
            supportsDocumentAnalysis: true, supportsReportCanvas: true)
        #expect(!sources.checked(turn, for: target, in: workspace.state))
        var changed = turn
        changed.includeLocal(TurnOption(UUID(), .reference, "More.md", "", eligible: true))
        #expect(!changed.acceptsReport(in: options, local: true))
        changed = turn
        changed.record = UUID()
        #expect(!target.accepts(changed, in: options))
        turn.remove(csv.id)
        #expect(turn.analysisDocuments == nil && turn.reportCanvas == nil)
        #expect(turn.analysisConnector == widget.id && turn.approved == [note.id])
        #expect(target.accepts(turn, in: options))
    }
}
