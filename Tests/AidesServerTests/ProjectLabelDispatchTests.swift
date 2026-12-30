import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ProjectLabelDispatchTests {
    // A supplemental message is a whole amendment. It cannot carry over
    // pending process or report approval, regardless of its wording.
    @Test(arguments: [false, true])
    func amendmentInvalidatesPendingActionAndPreservesVerifiedReceipts(checkCompleted: Bool) async throws {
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
                calls.withLock { $0.append(request.context) }
                return ModelOutput(text: "Recorded.", inputTokens: 11, outputTokens: 2)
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
        let active: ClaimedReply
        let pending: OperationDecision
        if checkCompleted {
            _ = try await f.service.decide(first.run.id, input: check, device: f.peer)
            active = try #require(try await store.claimQueuedReply())
            try #require(active.run.id == first.run.id)
            try #require(await run(active) == .waiting)
            pending = try await review(.createReport)
        } else {
            active = first
            pending = check
        }

        let amendment = (checkCompleted ? "插问：" + question : progress) + "\n" + update
        let receipt = try await f.sendFollowUp(to: active, mode: .steer, amendment, by: f.owner)
        #expect(receipt.answer == nil && receipt.status == .received)
        try #require(receipt.sequence == 2)
        await #expect(throws: (any Error).self) {
            try await f.service.decide(first.run.id, input: pending, device: f.peer)
        }
        let last = try #require(try await store.claimQueuedReply())
        try #require(last.run.id == first.run.id)
        try #require(await run(last) == .completed)
        let sent = calls.withLock { $0 }
        try #require(sent.count == 1)
        let final = sent[0]
        #expect(final.currentMessage.role == .user && final.currentMessage.text == original)
        #expect(final.userUpdates == [amendment])
        let text = try final.currentTextWithReferences()
        let before = try #require(text.range(of: original))
        let after = try #require(text.range(of: update))
        #expect(before.upperBound < after.lowerBound)
        #expect(text.components(separatedBy: update).count == 2)
        #expect(!text.contains(queued) && !text.contains(f.folder.path))
        let book = try await store.inspect { state, tx in
            try TaskLedger(tx).operations(last.run, in: state)
        }
        let facts = book.entries.filter { $0.status == .verified }.map(\.operation.action)
        #expect(facts == (checkCompleted ? [.inspect, .validate] : [.inspect]))
        #expect(book.entries.allSatisfy { $0.goalSequence == 0 || $0.goalSequence == nil })
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: file).path))
        let receipts = await store.snapshot().chatState(for: f.peer).chatFollowUps
        let saved = try #require(receipts.first { $0.id == receipt.id })
        #expect(saved.status == .applied && saved.answer == nil)
    }
}
