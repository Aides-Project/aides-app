import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ChatAgentProgressTests {
    @Test func workerLimitRequiresANewHostAndExactConsent() throws {
        let workspace = Workspace(preview: true)
        let chat = Chat(title: "Draft", role: .task, areaID: UUID())
        let local = try #require(workspace.state.chatModels.first { $0.kind.isLocal })
        let target = try #require(ChatTurnTarget(workspace, chat: chat, model: local))
        let docs = ["Table", "Excerpt", "Chapter", "Other"].map { TurnOption(UUID(), .reference, $0, "", eligible: true) }
        let legacy = ContextOptions(revision: 1, items: docs, supportsDocumentAnalysis: true)
        let modern = ContextOptions(revision: 1, items: docs, supportsDocumentAnalysis: true, analysisWorkerLimit: 3)
        let project = ContextOptions(revision: 1, items: docs, supportsDocumentAnalysis: true, analysisWorkerLimit: 2)
        let unknown = ContextOptions(revision: 1, items: docs, analysisWorkerLimit: 3)
        for count in 0...4 {
            var selection = target.initialSelection(1)
            let order = docs.prefix(count).reversed()
            for item in order { selection.includeLocal(item) }
            selection.analysisDocuments = selection.documents
            let supported = (1...3).contains(count)
            #expect(target.accepts(selection, in: modern) == supported)
            #expect(target.accepts(selection, in: legacy) == (count == 2))
            #expect(target.accepts(selection, in: project) == (1...2).contains(count))
            #expect(!target.accepts(selection, in: unknown))
            #expect(!selection.acceptsAnalysis(local: false))
            if supported {
                #expect(selection.chips(in: docs).map(\.id) == order.map(\.id))
                selection.lookup = true
                #expect(selection.acceptsAnalysis(local: false))
                selection.approved.removeLast()
                #expect(!selection.acceptsAnalysis(local: false))
            }
        }
    }

    #if DEBUG
    @Test func namesAndTerminalCountsFollowLanguage() throws {
        let suite = "chat-workers-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        DesktopLocalization.$shared.withValue(localization) {
            var table = AnalysisWorkerProgress(ordinal: 1, assignment: .tableReview)
            table.start(at: .now)
            table.finish(.completed, at: .now)
            var text = AnalysisWorkerProgress(ordinal: 2, assignment: .textReview)
            text.start(at: .now)
            text.finish(.timedOut, at: .now)
            var cancelled = AnalysisWorkerProgress(ordinal: 3)
            cancelled.finish(.cancelled, at: .now)
            localization.language = .simplifiedChinese
            #expect(ChatAgentProgress.summary(of: [table, text, cancelled]) == "已完成 1 / 3 项文档分析，1 项超时，1 项已取消")
            #expect(ChatAgentProgress.title(table).contains("数据复核"))
            #expect(ChatAgentProgress.choice(3).contains("3 位助手"))
            localization.language = .english
            #expect(ChatAgentProgress.summary(of: [table]) == "1 of 1 document analysis completed")
            #expect(ChatAgentProgress.summary(of: [table, text, cancelled]) == "1 of 3 document analyses completed, 1 timed out, 1 cancelled")
            #expect(ChatAgentProgress.title(text).contains("Passage review"))
            #expect(ChatAgentProgress.choice(1) == "Analyze with one agent")
        }
    }
    #endif
}
