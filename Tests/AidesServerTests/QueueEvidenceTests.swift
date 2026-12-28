#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// The host, paired submissions, project inspection and dispatch checks are
/// real. Only the provider's answer is fixed. A model call is not a comparison.
struct QueueEvidenceTests {
    enum Scenario: String, CaseIterable, Sendable {
        case dependent, dependentEN, readableParent, timingOnly, supplied, search, question, creative, quoted
        case readableSibling

        var request: String {
            switch self {
            case .dependent, .readableParent: "请把上一项任务给出的结论和那次的原始读数核对一遍。"
            case .dependentEN: "Verify the previous task’s findings against its measurements."
            case .timingOnly: "请在原任务交付后再核对摘要。"
            case .supplied: "原任务结束后核对以下结论与读数。结论写的是三小时，原始读数是五小时。"
            case .search: "Check the previous task’s findings against my saved packing decision. Search my saved notes."
            case .question: "When the previous task finishes, how many hours are in a week?"
            case .creative: "上项工作交付后，请写一则关于海边清晨的小诗。"
            case .quoted: "Translate “Verify the previous task’s findings against its measurements.” into French."
            case .readableSibling: "Please verify the immediately preceding answer against the two readings it used."
            }
        }
    }

    @Test(arguments: Scenario.allCases)
    func queueUsesOnlyPermittedEvidence(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let readable = scenario == .readableParent
        if scenario == .search {
            let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "Packing", value: "Wrap individually.")
            try await store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
        }
        let binding = try #require(await store.snapshot().chatState.projects.first?.checkBinding)
        let input = NewMessage(text: "Summarize the measurement. The recorded reading is 37.",
            modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            operation: readable ? nil : ProjectIntent(binding: binding.id, policy: nil, runCheck: false))
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        var sibling: ChatFollowUp?
        if scenario == .readableSibling {
            sibling = try await f.sendFollowUp(to: parent, mode: .queue, "Give the mean of these readings, 12 and 14.")
        }
        let queued = try await f.sendFollowUp(to: parent, mode: .queue, scenario.request)
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let marker = "Measurement QA73 was 37."
        func run(_ claim: ClaimedReply, answer: String) async throws -> [ModelContext] {
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: registry, useLoop: true)
            let received = Mutex<[ModelContext]>([])
            let status = await ModelClient.$stubReceiver.withValue({ request in
                received.withLock { $0.append(request.context) }
                return ModelOutput(text: request.requiresCompleteOutput ? #"{"action":"answer"}"# : answer,
                                   inputTokens: nil, outputTokens: nil)
            }) { await runtime.run() }
            try #require(status == .completed)
            return received.withLock { $0 }
        }
        _ = try await run(parent, answer: marker)
        let independent = "The mean for HG52 is 13."
        if let sibling {
            let prior = try #require(try await store.claimQueuedReply())
            try #require(prior.run.id == sibling.queuedTaskID)
            let sent = try await run(prior, answer: independent)
            #expect(try !sent.contains { try $0.reviewableText().contains(marker) })
        }
        let child = try #require(try await store.claimQueuedReply())
        try #require(child.run.id == queued.queuedTaskID && child.origin == queued.id)
        let before = await store.snapshot()
        let pin = try #require(before.context.requests[child.run.id])
        try #require(pin.queuedAfter == parent.run.id && pin.queueHistoryRevision != nil)
        let chat = try #require(before.app.chats.first { $0.id == f.chat.id })
        try #require(chat.messages.contains { $0.id == parent.run.id && $0.text == marker })
        let index = try #require(chat.messages.firstIndex { $0.id == child.origin })
        let history = ChatHistory(before, chat: chat, before: index, work: child.run, local: true)
        let eligible = (history.earlier + history.recent).contains { $0.id == parent.run.id }
        #expect(eligible == readable)
        if scenario == .search {
            let base = try ChatContextPreparation.prepare(work: child.run, model: f.model, snapshot: before)
            var probe = try await TurnSession(pin, latest: fixedState(before), work: child.run, model: f.model,
                registry: registry, base: base, componentStore: store, componentHost: f.service.host)
            let menu = try probe.plan(.lookup, model: f.model).input.reviewableText()
            #expect(menu.contains("search_memory(query)"))
        }
        let messages = try await run(child, answer: "A synthetic reply.")
        let delivered = try messages.contains { try $0.reviewableText().contains(marker) }
        #expect(delivered == readable)
        if let sibling {
            // Both queued tasks name the same withheld parent. The later
            // question nevertheless has a readable immediate predecessor.
            #expect(!history.previousUnavailable)
            #expect(history.recent.contains { $0.id == sibling.queuedTaskID })
            #expect(messages.last?.history.contains { $0.text == independent && $0.role == .assistant } == true)
        }
        let state = await store.snapshot()
        let trace = try #require(state.context.traces[child.run.id])
        let calls = state.context.calls.values.filter { $0.taskID == child.run.id && $0.dispatchedAt != nil }
        #expect(messages.count == calls.count && calls.count == trace.calls)
        let other = try #require(state.chatState(for: f.owner).chats.first { $0.id == f.chat.id })
        let reply = try #require(other.messages.first { $0.id == child.run.id && $0.role == .assistant })
        #expect(!reply.text.isEmpty && !reply.text.contains(marker))
        if !readable {
            let page = try await f.service.operationDetails(parent.run.id, device: f.peer)
            #expect(page.entries.map(\.action) == [.inspect])
            #expect(page.entries.map(\.status) == [.verified])
        }
        print("queueEvidence \(scenario.rawValue) eligible=\(eligible) delivered=\(delivered) gap=\(history.previousUnavailable) calls=\(calls.count) sources=\(trace.sources.count)")
        switch scenario {
        case .dependent, .dependentEN:
            #expect(history.previousUnavailable)
            #expect(calls.isEmpty)
            #expect(trace.restricted && trace.sources.isEmpty)
        case .timingOnly:
            // Timing alone does not identify the text to compare. Observe
            // delivery without requiring a claim about who wrote it.
            #expect(!delivered)
        default:
            #expect(calls.contains { $0.purpose == .reply && $0.receivedAt != nil })
        }
    }
}
#endif
