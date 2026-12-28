import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ProjectLabelDispatchTests {
    // Exercise both real approvals and the actual local-generation boundary.
    // The two synthetic replies supply no evidence of model compliance.
    @Test func revisedLabelReachesTheReportReplyWithoutRelabellingTheArtifact() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let app = await store.snapshot().chatState
        let model = try #require(app.models.first { $0.kind == .mlx && $0.canRun })
        let binding = try #require(app.projects.first?.checkBinding)
        let file = "dispatch.md"
        let original = "Run check.sh and create dispatch.md. Reply in two lines. First give the release label BX87, then state whether the check passed and the report was created and verified."
        let update = "Correction: use the release label HY64. Keep the two-line format."
        let queued = "请只回复本次发运交接号 ZK63。"
        let progress = "目前到哪一步了？"
        let question = "请只回答数字，一小时有多少分钟？"
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: file)
        let input = NewMessage(text: original, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let first = try #require(try await store.claimQueuedReply())
        let calls = Mutex<[ModelContext]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                let count = calls.withLock { $0.append(request.context); return $0.count }
                return ModelOutput(text: count == 1 ? "60" : "Recorded.", inputTokens: 11, outputTokens: 2)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        }
        func review(_ action: ProjectAction) async throws -> OperationDecision {
            let page = try await f.service.operationDetails(first.run.id, device: f.peer)
            let entry = try #require(page.entries.last)
            try #require(entry.action == action && entry.status == .pending)
            return OperationDecision(id: entry.id, fingerprint: entry.fingerprint,
                                     sequence: try #require(page.sequence), approve: true)
        }

        try #require(await run(first) == .waiting)
        let check = try await review(.validate)
        try await f.sendFollowUp(to: first, mode: .queue, queued)
        let status = try await f.sendFollowUp(to: first, mode: .steer, progress, by: f.owner)
        #expect(status.status == .applied && status.answer != nil)
        let change = try await f.sendFollowUp(to: first, mode: .steer, update)
        try #require(change.sequence == 3)
        _ = try await f.service.decide(first.run.id, input: check, device: f.peer)
        let next = try #require(try await store.claimQueuedReply())
        try #require(next.run.id == first.run.id)
        try #require(await run(next) == .waiting)
        let write = try await review(.createReport)
        let side = try await f.sendFollowUp(to: next, mode: .steer, "插问：" + question)
        _ = try await f.service.decide(first.run.id, input: write, device: f.owner)
        let last = try #require(try await store.claimQueuedReply())
        try #require(last.run.id == first.run.id)
        try #require(await run(last) == .completed)

        let sent = calls.withLock { $0 }
        try #require(sent.count == 2)
        #expect(sent[0].currentMessage.sourceMessageID == side.id)
        #expect(sent[0].currentMessage.text == question && sent[0].userUpdates.isEmpty)
        #expect(sent[0].history.isEmpty && sent[0].blocks.isEmpty)
        let final = sent[1]
        #expect(final.currentMessage.role == .user && final.currentMessage.text == original)
        #expect(final.userUpdates == [update])
        let text = try final.currentTextWithReferences()
        let before = try #require(text.range(of: original))
        let after = try #require(text.range(of: update))
        #expect(before.upperBound < after.lowerBound)
        #expect(text.components(separatedBy: update).count == 2)
        for other in [queued, question, progress, f.folder.path] {
            #expect(!text.contains(other))
        }
        let observation = try #require(final.blocks.first { $0.kind == .progress && $0.text.contains(file) })
        #expect(observation.text.contains("verified its identity"))
        for label in ["BX87", "HY64"] {
            #expect(!observation.text.contains(label))
            #expect(!final.applicationInstructions.contains(label))
        }
        let book = try await store.inspect { state, tx in try TaskLedger(tx).operations(last.run, in: state) }
        #expect(book.entries.map(\.goalSequence) == [0, 3, 3, 3])
        #expect(book.entries.allSatisfy { $0.status == .verified })
        let actual = try String(contentsOf: f.folder.appending(path: file), encoding: .utf8)
        #expect(actual.contains(write.id.uuidString) && !actual.contains("BX87") && !actual.contains("HY64"))
        let receipts = await store.snapshot().chatState(for: f.peer).chatFollowUps
        #expect(receipts.first { $0.id == change.id }?.status == .applied)
        #expect(receipts.first { $0.id == side.id }?.answer == "60")
    }
}
