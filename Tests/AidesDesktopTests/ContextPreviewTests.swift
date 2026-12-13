import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct ContextPreviewTests {
    @Test func pickerRequiresEligiblePreviewAndBothLanguagesHaveActions() {
        let allowed = TurnOption(UUID(), .reference, "Sample", "", eligible: true)
        let denied = TurnOption(UUID(), .reference, "Sample", "", eligible: false)
        var selection = TurnSelection(revision: 1)
        #expect(!allowed.canChoose(local: false, preview: nil, selection: selection))
        #expect(allowed.canChoose(local: false, preview: "Sample", selection: selection))
        #expect(!denied.canChoose(local: false, preview: "Sample", selection: selection))
        #expect(denied.canChoose(local: true, preview: nil, selection: selection))
        selection.approved = [allowed.id]
        #expect(allowed.canChoose(local: false, preview: nil, selection: selection))
        for key in ["Cloud approval", "Review content", "Stop reply", "Retry reply", "Context used",
                    "Use once", "Allow up to 3 additional lookup requests",
                    "Context or authorization changed. Review your selection and send a new message."] {
            #expect(L10n.lookup(key, language: .english) == key)
            #expect(L10n.lookup(key, language: .simplifiedChinese) != key)
        }
    }

    private struct Fixture: Decodable { let port: Int; let credential: AccountCredential }
    private struct Empty: Encodable {}

    // Only run explicitly against a fresh, already running scripts/test-context.py --preview host.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_CONTEXT_PREVIEW"] != nil))
    func pairedDesktopReadsPreviewAndEvidenceAndStopsRetriedDraft() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TEST_CONTEXT_PREVIEW"])
        let directory = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let temporary = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath()
        try #require(directory.deletingLastPathComponent().pathComponents == temporary.pathComponents)
        try #require(directory.lastPathComponent.hasPrefix("aides-context-preview-"))
        let data = try Data(contentsOf: directory.appending(path: "data/preview.json"))
        let host = try JSONDecoder().decode(Fixture.self, from: data)
        try #require(host.port > 1024 && host.port != 8317)
        let endpoint = try ServerEndpoint("http://127.0.0.1:\(host.port)")
        let client = ServerClient(endpoint: endpoint, credential: host.credential)
        let state: AppState = try await client.get(["state"])
        let chat = try #require(state.chats.first { $0.title == "验收核对" })
        let message = try #require(chat.messages.last { $0.role == .assistant })
        let options: ContextOptions = try await client.post(["context","options"], body: OptionsRequest(chat))
        let doc = try #require(options.items.first { $0.kind == .reference })
        let preview: ContextEvidence = try await client.post(["context","preview",doc.id.uuidString,
            String(options.revision)], body: OptionsRequest(chat))
        let trace: ContextTrace = try await client.get(["context","trace", message.id.uuidString])
        let citation = try #require(trace.sources.first { $0.location.id == doc.id })
        let source: ContextEvidence = try await client.get(["context","source", message.id.uuidString, citation.id])
        #expect(preview.text.contains("断网恢复") && source.text.contains("断网恢复"))
        if let approval = state.chats.first(where: { $0.title == "Approval sample" }) {
            let choices: ContextOptions = try await client.post(["context","options"], body: OptionsRequest(approval))
            let eligible = try #require(choices.items.first { $0.kind == .reference && $0.eligible })
            let selection = TurnSelection(revision: choices.revision)
            #expect(!eligible.canChoose(local: false, preview: nil, selection: selection))
            let content: ContextEvidence = try await client.post(["context","preview",eligible.id.uuidString,
                String(choices.revision)], body: OptionsRequest(approval))
            #expect(content.text.contains("OTHER-AREA-83") && !content.text.contains("断网恢复"))
            #expect(eligible.canChoose(local: false, preview: content.text, selection: selection))
        }
        let interrupted = try #require(state.chats.first { $0.title == "Stop and retry" })
        let work = try #require(state.tasks.first { $0.chatID == interrupted.id && $0.status == .waiting })
        try #require(state.models.contains { $0.id == work.modelID && $0.kind == .mock && $0.model == "context-pause-fixture" })
        let pathToTask = ["tasks", work.id.uuidString]
        let _: AppState = try await client.post(pathToTask + ["resume"], body: Empty())
        let polls = WorkspaceSubscriptions.Source.server(client)
        let draft = try await polls.preview(nil)
        let active = try #require(draft.preview)
        #expect(active.text == "Pending fixture draft" && active.id == work.id)
        let stopped: AppState = try await client.post(pathToTask + ["cancel"], body: Empty())
        let cleared = try await polls.preview(active)
        #expect(cleared.preview == nil)
        #expect(stopped.tasks.first { $0.id == work.id }?.status == .cancelled)
        #expect(stopped.chats.first { $0.id == interrupted.id }?.messages.count == 1)
    }
}
