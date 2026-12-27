import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ProgressFollowUpTests {
    @Test(arguments: [false, true], [false, true])
    func statusDuringAStreamLeavesTheLastRewriteForARealEdit(_ edit: Bool, _ mixed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "列出海报的三个标题。最后一行写上本次海报编号 AZ73，必须包含编号。"
        let change = "编号改为 GH42，仍然保留三个标题。"
        let update = mixed ? "进度怎么样？先告诉我，然后继续完成原计划，" +
            (edit ? change : "保留最后的海报编号。") : "到哪一步了？"
        let input = NewMessage(text: goal, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let queued = try await f.sendFollowUp(to: parent, mode: .queue, "刚才最后用了哪个编号？")
        let calls = Mutex<[[String]]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let step = calls.withLock { $0.append(request.context.userUpdates); return $0.count }
                #expect(request.context.currentMessage.text == goal)
                let code = request.context.userUpdates.contains(change) ? "GH42" : "AZ73"
                await emit("1. 晨光")
                if step == 1 {
                    let ack = try await f.sendFollowUp(to: parent, mode: .steer, update)
                    #expect(ack.answer != nil && ack.progress?.taskID == parent.run.id && ack.text == update)
                    let live = await store.snapshot()
                    let steering = try #require(live.context.requests[parent.run.id]?.steering)
                    if mixed && edit {
                        #expect(ack.status == .received && steering.entries.map(\.text) == [change])
                    } else {
                        #expect(ack.status == .applied && steering == SteeringSnapshot())
                        if edit { try await f.sendFollowUp(to: parent, mode: .steer, change, by: f.owner) }
                    }
                } else if step == 2 && edit {
                    let last = try await f.sendFollowUp(to: parent, mode: .steer, "What is the status?")
                    #expect(last.answer != nil && last.status == .applied)
                    try await f.expectFinalSlotConflict(parent, "请再改为 KP77。")
                    try await f.expectFinalSlotConflict(parent, "插问：五加七是多少？")
                }
                return ModelOutput(text: "1. 晨光\n2. 清雨\n3. 落霞\n" + code, inputTokens: 12, outputTokens: 8)
            })
        let registry = ComponentRegistry(workspace: service.host.directory)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let outcome = await AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                         registry: registry, useLoop: true).run()
        #expect(calls.withLock { $0 } == (edit ? [[], [change]] : [[]]))
        try #require(outcome == .completed)
        let state = await store.snapshot()
        let receipts = state.chatState(for: f.peer).chatFollowUps.filter { $0.mode == .steer }
        #expect(receipts.count == (edit ? (mixed ? 2 : 3) : 1) && receipts.allSatisfy { $0.status == .applied })
        let replies = state.context.calls.values.filter { $0.taskID == parent.run.id && $0.purpose == .reply }
        #expect(replies.count == (edit ? 2 : 1))
        #expect(state.context.traces[parent.run.id]?.calls == replies.count)
        let successor = try #require(try await store.claimQueuedReply())
        #expect(successor.run.id == queued.queuedTaskID)
        let snapshot = await store.snapshot()
        let base = try ChatContextPreparation.prepare(work: successor.run, model: model, snapshot: snapshot)
        #expect(base.history.contains { $0.role == .assistant && $0.text.contains(edit ? "GH42" : "AZ73") })
        #expect(!base.history.contains { $0.text.contains("到哪一步") || $0.text.contains("What is the status") })
    }

    @Test(arguments: ["插问：到哪一步了？继续原任务。", "Quick question: Where are we? Resume the task."])
    func bareResumptionDoesNotAcknowledgeAnEarlierPendingCorrection(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Draft an outline.")
        let first = try await f.sendFollowUp(to: parent, mode: .steer, "Keep three headings.")
        let ack = try await f.sendFollowUp(to: parent, mode: .steer, text, by: f.owner)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[parent.run.id])
        #expect(ack.answer != nil && ack.status == .applied)
        #expect(pin.followUps?.first?.display == first)
        #expect(pin.steering.entries.map(\.id) == [first.id] && !pin.hasQuestion)
    }

    @Test(arguments: [
        ("到哪一步了？后面只读，不要写入。", "后面只读，不要写入。"),
        ("Keep the code QX18. What is the status?", "Keep the code QX18. What is the status?"),
        ("请把“到哪一步了？”写进标题。", "请把“到哪一步了？”写进标题。"),
        ("Progress? Then continue the outline, use green.", "use green."),
        ("进度怎么样？继续原计划，保留最后的编号。另加一段英文。", "保留最后的编号。另加一段英文。"),
        ("What is the status? Then resume in Spanish.", "Then resume in Spanish."),
        ("进度如何？继续原任务，禁止使用聊天记录。", "禁止使用聊天记录。")
    ])
    func aStatusPhraseCannotDiscardAnInstruction(_ text: String, _ instruction: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Draft a summary.")
        let ack = try await f.sendFollowUp(to: parent, mode: .steer, text)
        let state = await f.service.store.snapshot()
        let steering = try #require(state.context.requests[parent.run.id]?.steering)
        #expect(ack.status == .received && ack.text == text)
        #expect(steering.entries.map(\.text) == [instruction])
        if text.contains("只读") { #expect(steering.readOnly) }
        if text.contains("聊天记录") { #expect(steering.excludesHistory && steering.noLookup) }
    }
}
