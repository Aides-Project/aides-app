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
        let source = WorkspaceSubscriptions.Source.server(client)
        let baseline = try await source.connect()
        let sync = try #require(baseline.sync)
        let state = baseline.state
        let chat = try #require(state.chats.first { $0.title == "验收核对" })
        let message = try #require(chat.messages.last { $0.role == .assistant })
        let options: ContextOptions = try await client.post(["context","options"], body: OptionsRequest(chat))
        let doc = try #require(options.items.first { $0.kind == .reference && $0.label == "验收标准.md" })
        let preview: ContextEvidence = try await client.post(["context","preview",doc.id.uuidString,
            String(options.revision)], body: OptionsRequest(chat))
        let trace: ContextTrace = try await client.get(["context","trace", message.id.uuidString])
        let citation = try #require(trace.sources.first { $0.location.id == doc.id })
        let evidence: ContextEvidence = try await client.get(["context","source", message.id.uuidString, citation.id])
        #expect(preview.text.contains("断网恢复") && evidence.text.contains("断网恢复"))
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
        let incremental = try #require(source.sync)
        for title in ["直接回复", "改查重连记录", "缺少重连记录"] {
            let example = try #require(state.chats.first { $0.title == title })
            let origin = try #require(example.messages.first { $0.role == .user })
            let reply = try #require(example.messages.first { $0.role == .assistant })
            let rows = ChatReplyRows(chat: example, tasks: state.tasks, origins: sync.origins)
            #expect(example.messages.count == 2)
            if title == "直接回复" {
                #expect(rows.byOrigin.isEmpty)
                continue
            }
            let item = try #require(rows.byOrigin[origin.id])
            #expect(item.id == reply.id && sync.progress[item.id] == nil)
            let detail = try await incremental.progress(item.id, 0)
            var steps = ReplyHistory()
            try steps.append(detail, for: item, origin: origin.id)
            #expect(steps.events.contains { $0.phase == .gap })
            #expect(steps.events.contains { $0.phase == .adjusted })
            let final = try #require(steps.events.last)
            #expect(final.status == .completed)
            #expect((final.missing == 0) == (title == "改查重连记录"))
        }
        let interrupted = try #require(state.chats.first { $0.title == "Stop and retry" })
        let work = try #require(state.tasks.first { $0.chatID == interrupted.id && $0.status == .waiting })
        try #require(state.models.contains { $0.id == work.modelID && $0.kind == .mock && $0.model == "context-pause-fixture" })
        let pathToTask = ["tasks", work.id.uuidString]
        let waiting = try #require(sync.progress[work.id])
        try #require(waiting.status == .waiting)
        let subscriptions = WorkspaceSubscriptions()
        var visible = state
        var received = [TaskProgress]()
        let drafts = AsyncStream<ReplyPreview>.makeStream()
        var nextDraft = drafts.stream.makeAsyncIterator()
        let polling = subscriptions.start(using: source, after: sync, state: { visible },
                                          revision: { visible.revision }) { update in
            switch update {
            case .merged(let merge):
                if let changed = merge.state { visible = changed }
                received += merge.events.filter { $0.taskID == work.id }
                if received.last?.status == .cancelled { subscriptions.stop() }
            case .draft(let value):
                drafts.continuation.yield(value)
            default:
                Issue.record("Unexpected fallback or resnapshot during a reply")
                subscriptions.stop()
                drafts.continuation.finish()
            }
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            Issue.record("Timed out waiting for the isolated subscription")
            subscriptions.stop()
            drafts.continuation.finish()
        }
        defer {
            subscriptions.stop()
            deadline.cancel()
        }
        let _: AppState = try await client.post(pathToTask + ["resume"], body: Empty(),
            query: [URLQueryItem(name: "after", value: String(waiting.sequence))])
        let active = try #require(await nextDraft.next())
        #expect(active.text == "Pending fixture draft" && active.id == work.id)
        let stopped: AppState = try await client.post(pathToTask + ["cancel"], body: Empty())
        await polling.value
        let claimed = try #require(received.first { $0.phase == .started })
        #expect(claimed.attemptID != waiting.attemptID && claimed.attemptID == active.ownerAttemptID)
        #expect(received.first?.phase == .resumed && received.last?.phase == .cancelled)
        #expect(received.map(\.sequence) == (1...received.count).map { waiting.sequence + $0 })
        #expect(visible.tasks.first { $0.id == work.id }?.status == .cancelled)
        #expect(visible.chats.first { $0.id == interrupted.id }?.messages.count == 1)
        let cleared = try await source.preview(active)
        #expect(cleared.preview == nil)
        #expect(stopped.tasks.first { $0.id == work.id }?.status == .cancelled)
        #expect(stopped.chats.first { $0.id == interrupted.id }?.messages.count == 1)
    }
}
