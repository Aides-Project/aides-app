import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct AnalysisSelectionTests {
    @Test func documentOrderAndExplicitConsent() throws {
        let docs = ["A", "B", "C"].map { TurnOption(UUID(), .reference, $0, "", eligible: true) }
        var selection = TurnSelection(revision: 1)
        selection.includeLocal(docs[1])
        selection.includeLocal(docs[0])
        #expect(selection.analysisDocuments == nil)
        selection.analysisDocuments = selection.documents
        #expect(selection.chips(in: docs).map(\.label) == ["B", "A"])
        var changed = selection
        changed.remove(docs[0].id)
        #expect(changed.analysisDocuments == nil)
        changed = selection
        changed.includeLocal(docs[2])
        #expect(changed.analysisDocuments == nil)
        let legacy = Data(#"{"revision":1,"items":[]}"#.utf8)
        #expect(try JSONDecoder().decode(ContextOptions.self, from: legacy).supportsDocumentAnalysis != true)
    }

    @Test func localizedOptIn() {
        #expect(L10n.lookup("Analyze with two agents", language: .english) == "Analyze with two agents")
        #expect(L10n.lookup("Analyze with two agents", language: .simplifiedChinese) == "使用两位助手分别分析")
    }
}
