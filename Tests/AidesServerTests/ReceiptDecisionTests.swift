import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ReceiptDecisionTests {
    // A real write with an isolated check script. Change the request after
    // the first generation has started, then inspect the replacement input.
    @Test(arguments: ["Rename the report to spruce.md instead.", "撤销刚才写入的报告。"])
    func replacingTheGoalCannotRelabelACompletedWrite(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let local = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let app = try await f.service.setApproval(f.chat.id,
            change: .init(mode: .full, previous: nil, confirmed: true), device: f.owner)
        let binding = try #require(app.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: app.chats.first?.approval?.version,
                                   runCheck: true, report: "cedar.md")
        let input = NewMessage(text: "Run check.sh and create cedar.md", modelID: model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let count = Mutex(0)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                let index = count.withLock { $0 += 1; return $0 }
                if index == 1 {
                    try await f.sendFollowUp(to: parent, mode: .steer, change)
                } else {
                    #expect(request.context.userUpdates == [change])
                    let fact = try #require(request.context.blocks.first { $0.kind == .progress && $0.text.contains("verified its identity") })
                    #expect(fact.text.contains("cedar.md"))
                    #expect(fact.text.contains("original request"))
                    #expect(!fact.text.contains("spruce.md") && !fact.text.contains(f.folder.path))
                    #expect(!request.context.applicationInstructions.contains("replace earlier values everywhere"))
                }
                return ModelOutput(text: "Recorded.", inputTokens: 40, outputTokens: 3)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local.library, client: client)
        let status = await AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        #expect(status == .completed)
        #expect(count.withLock { $0 } == 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.folder.path)
        #expect(files.filter { $0.hasSuffix(".md") } == ["cedar.md"])
        let book = try await store.inspect { state, tx in try TaskLedger(tx).operations(parent.run, in: state) }
        #expect(book.entries.filter { $0.operation.action == .createReport && $0.status == .verified }.count == 1)
    }
}

extension ReceiptDecisionTests {
    @Test(arguments: [ChatFollowUpMode.queue, .steer],
          ["Keep the name cedar.md.", "例句是“请把报告改为 spruce.md。”沿用原要求。",
                      "保留当前报告，例句是“请改成别的文件.md”。", "Keep cedar.md. Example: “other.md”.",
                      "保留 cedar.md，参考 notes.md。", "Keep cedar.md. Refer to LOG.md."])
    func onlySteeringFreezesFurtherWritesEvenWhenTheNameIsUnchanged(_ mode: ChatFollowUpMode, _ wording: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "cedar.md")
        let input = NewMessage(text: "Run check.sh and create cedar.md", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let original = try #require(await store.snapshot().context.requests[parent.run.id])
        #expect(!original.steering.blocks(.createReport))
        #expect(original.projectWork?.intent == intent)
        let receipt = try await f.sendFollowUp(to: parent, mode: mode, wording)
        let request = try #require(await store.snapshot().context.requests[parent.run.id])
        #expect(request.projectWork == original.projectWork)
        #expect(request.projectWork?.intent.report == "cedar.md")
        if mode == .steer {
            #expect(receipt.status == .received)
            #expect(request.steering.entries.map(\.id) == [receipt.id])
            #expect(request.steering.entries.map(\.text) == [wording])
            #expect(request.steering.blocks(.validate) && request.steering.blocks(.createReport))
            #expect(!request.steering.blocks(.inspect))
        } else {
            #expect(receipt.status == .queued)
            #expect(request.steering == original.steering)
            #expect(!request.steering.blocks(.createReport))
        }
    }

    @Test(arguments: [false, true],
          ["Keep the name cedar.md.", "引文：“另一个名字.md”。改为『周报.md』。", "报告改成周报.md。", "把名字换成『周报.md』。", "Use spruce.md instead.",
           "Keep cedar.md. Replace the report with notes.md.", "保留 cedar.md，或改名为 next.md？"])
    func anAmendedRequestCannotUseAnOldApproval(_ voted: Bool, _ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let intent = ProjectIntent(binding: binding.id, policy: nil, runCheck: true, report: "cedar.md")
        let input = NewMessage(text: "Run check.sh and create cedar.md", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, operation: intent)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: .init(workspace: service.host.directory), useLoop: true).run()
        }
        func vote(after status: WorkStatus, for action: ProjectAction) async throws -> OperationDecision {
            let review = try await service.operationDetails(parent.run.id, device: f.peer)
            let steps = review.entries.map { "\($0.action.rawValue) \($0.status.rawValue) \($0.reason)" }
            try #require(status == .waiting, "Expected approval for \(action.rawValue), got \(status) after \(steps)")
            let pending = try #require(review.entries.last)
            try #require(pending.action == action && pending.status == .pending)
            return OperationDecision(id: pending.id, fingerprint: pending.fingerprint,
                                     sequence: try #require(review.sequence), approve: true)
        }
        let check = try await vote(after: execute(parent), for: .validate)
        _ = try await service.decide(parent.run.id, input: check, device: f.owner)
        let resumed = try #require(try await store.claimQueuedReply())
        let original = try await vote(after: execute(resumed), for: .createReport)
        if voted { _ = try await service.decide(parent.run.id, input: original, device: f.owner) }
        try await f.sendFollowUp(to: resumed, mode: .steer, change)
        await #expect(throws: (any Error).self) {
            try await service.decide(parent.run.id, input: original, device: f.owner)
        }
        let next = try #require(try await store.claimQueuedReply())
        #expect(await execute(next) == .completed)
        let files = try FileManager.default.contentsOfDirectory(atPath: f.folder.path)
        #expect(!files.contains { $0.hasSuffix(".md") })
        let review = try await service.operationDetails(parent.run.id, device: f.peer)
        #expect(review.plan?.steps.map(\.status) == [.verified, .verified, .denied, nil])
    }
}
