import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct SideQuestionBoundaryTests {
    private func item(_ text: String, sequence: Int = 1) -> RunFollowUp {
        let receipt = ChatFollowUp(id: UUID(), chatID: UUID(), taskID: UUID(), originMessageID: UUID(),
            attemptID: UUID(), mode: .steer, text: text, sequence: sequence, status: .received, queuedTaskID: nil)
        return RunFollowUp(deviceID: UUID(), requestID: UUID(), digest: "test", display: receipt)
    }

    @Test(arguments: [
        "Side question: What is a sonnet? Resume the task, keep both examples. End with a date.",
        "How many? Then resume in Spanish.", "插问：晨星和昏星有什么区别？继续原任务。",
        "请翻译“什么是朔月？”继续原任务。", "Should I write a report? Do not read the file.",
        "Write first.md instead.", "Keep the name result.md.", "Keep both dates.",
        "Keep both dates.\nKeep both dates.", "What is the status?"
    ])
    func aSupplementIsOneUserMessage(_ text: String) throws {
        let first = item("Keep both dates.")
        let next = item(text, sequence: 2)
        let updates = SteeringSnapshot([first, next])
        #expect(updates.entries.map(\.text) == [first.display.text, text])
        #expect(updates.sequence == 2 && !updates.noLookup && !updates.excludesHistory)
        #expect(updates.readOnly && updates.blocks(.createReport) && !updates.blocks(.inspect))
        #expect(!next.hostProgressOnly && !next.legacyDelivery)
        let old = try SteeringSnapshot([first]).editStamp()
        #expect(try updates.editStamp() != old)
    }

    @Test func aStampBindsTheExactBytesAndAuthor() throws {
        let composed = item("Continue with café?")
        var decomposed = composed
        let d = composed.display
        decomposed.display = ChatFollowUp(id: d.id, chatID: d.chatID, taskID: d.taskID,
            originMessageID: d.originMessageID, attemptID: d.attemptID, mode: .steer,
            text: d.text.decomposedStringWithCanonicalMapping, sequence: d.sequence,
            status: d.status, queuedTaskID: nil)
        let other = RunFollowUp(deviceID: UUID(), requestID: composed.requestID,
                                digest: composed.digest, display: d)
        let original = SteeringSnapshot([composed])
        let stamp = try original.editStamp()
        for changed in [decomposed, other] {
            let revised = SteeringSnapshot([changed])
            #expect(revised != original)
            #expect(try revised.editStamp() != stamp)
        }
    }

    @Test(arguments: [true, false])
    func aLegacySplitIsNeverReinterpretedAsAnOrdinaryAmendment(_ separate: Bool) {
        var side = item("Side question: What is an oak? Resume the list.")
        side.independentQuestion = separate
        #expect(side.legacyDelivery && side.steeringText == nil)
        let stale = SteeringSnapshot([side])
        #expect(stale.entries.isEmpty && stale.noLookup && stale.excludesHistory)
        #expect(stale.blocks(.inspect) && stale.blocks(.createReport))
    }

    @Test(arguments: [false, true])
    func interruptedMainReservesTheLastSlotEvenAcrossResume(_ beforeInterrupt: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let input = NewMessage(text: "Write a welcome.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let first = UUID()
        try await store.update { state in
            try state.reserveCall(first, for: parent, purpose: .reply, modelID: f.model.id)
            state.context.calls[first]?.dispatchedAt = .now
        }
        let amendment = "Side question: What is a stanza? Resume the welcome, keep the final heading."
        if beforeInterrupt {
            try await f.sendFollowUp(to: parent, mode: .steer, amendment)
        }
        try await store.update { try $0.stopReply(parent, status: .waiting, reason: "interrupted") }
        let queued = try await f.sendFollowUp(to: parent, mode: .queue, "Later, write a second version.")
        _ = try await f.service.resumeTask(parent.run.id, deviceID: f.owner)
        let next = try #require(try await store.claimQueuedReply())
        #expect(next.run.id == parent.run.id && next.owner.attemptID != parent.owner.attemptID)
        if !beforeInterrupt { try await f.sendFollowUp(to: next, mode: .steer, amendment) }
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let runtime = AgentRuntime(next, gateway: gateway, notifications: ReplyNotifications(),
            registry: .init(workspace: f.service.host.directory), useLoop: true)
        try #require(await runtime.run() == .completed)
        let state = await store.snapshot()
        let calls = state.context.calls.filter { $0.value.taskID == parent.run.id && $0.value.purpose == .reply }
        #expect(calls.count == OperationLimits.replies && calls[first]?.receivedAt == nil)
        #expect(calls.values.filter { $0.receivedAt != nil }.count == 1)
        let side = state.context.requests[parent.run.id]?.followUps?.first { $0.display.mode == .steer }
        #expect(side?.sideDispatchID == nil && side?.display.answer == nil)
        #expect(side?.display.status == .applied && side?.steeringText == amendment)
        #expect(side?.independentQuestion == nil && side?.sideReplyID == nil)
        #expect(try await store.claimQueuedReply()?.run.id == queued.queuedTaskID)
    }
}
