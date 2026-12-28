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
        case readableSibling, restart, revoked, amended, negated, quotedZH, conditional, inline, timingEN, creativeEN
        case searchable

        var request: String {
            switch self {
            case .dependent, .readableParent: "请把上一项任务给出的结论和那次的原始读数核对一遍。"
            case .dependentEN, .amended, .searchable: "Verify the previous task’s findings against its measurements."
            case .timingOnly: "请在原任务交付后再核对摘要。"
            case .supplied: "原任务结束后核对以下结论与读数。结论写的是三小时，原始读数是五小时。"
            case .search: "Check the previous task’s findings against my saved packing decision. Search my saved notes."
            case .question: "When the previous task finishes, how many hours are in a week?"
            case .creative: "上项工作交付后，请写一则关于海边清晨的小诗。"
            case .quoted: "Translate “Verify the previous task’s findings against its measurements.” into French."
            case .readableSibling: "Please verify the immediately preceding answer against the two readings it used."
            case .restart: "Compare the last task's summary with its source."
            case .revoked: "请检查前一项任务的报告与其依据。"
            case .negated: "Do not verify the previous task’s findings against its measurements. Explain the procedure."
            case .quotedZH: "把“请检查前一项任务的报告与其依据”改写成一行标题。"
            case .conditional: "If I supply the results, check the previous task's figures against its source."
            case .inline: "Compare the last task's summary with its source. Summary = 45. Source = 40 + 5."
            case .timingEN: "After the previous task, compare the terms forecast and observation."
            case .creativeEN: "Write a fictional account of verifying the previous task’s findings against its measurements."
            }
        }

        var needsMaterial: Bool {
            switch self {
            case .dependent, .dependentEN, .restart, .revoked: true
            default: false
            }
        }
    }

    @Test(arguments: Scenario.allCases)
    func queueUsesOnlyPermittedEvidence(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let readable = scenario == .readableParent
        if scenario == .search || scenario == .searchable {
            // Use the same comparison as the empty-authority case, changing
            // only the independently saved evidence available at enqueue.
            let note = ContextNote(scope: .chat(f.chat.id), type: .fact,
                topic: scenario == .search ? "Packing" : "Measurements",
                value: scenario == .search ? "Wrap individually." : "Calibrated measurements for XR19 were 17 and 18.")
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
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let marker = "Measurement QA73 was 37."
        func run(_ claim: ClaimedReply, answer: String, on service: AidesService) async throws -> [ModelContext] {
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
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
        _ = try await run(parent, answer: marker, on: f.service)
        let independent = "The mean for HG52 is 13."
        if let sibling {
            let prior = try #require(try await store.claimQueuedReply())
            try #require(prior.run.id == sibling.queuedTaskID)
            let sent = try await run(prior, answer: independent, on: f.service)
            #expect(try !sent.contains { try $0.reviewableText().contains(marker) })
        }
        let service: AidesService
        if scenario == .restart { service = try await AidesService(host: f.service.host) }
        else { service = f.service }
        if scenario == .revoked {
            _ = try await service.setFolder(f.project.id, change: .init(remove: binding.id), device: f.owner)
        }
        let child = try #require(try await service.store.claimQueuedReply())
        try #require(child.run.id == queued.queuedTaskID && child.origin == queued.id)
        let update = "Use these supplied readings instead. The stated result is 17 and the measurement is 19."
        if scenario == .amended { try await f.sendFollowUp(to: child, mode: .steer, update, by: f.owner) }
        let before = await service.store.snapshot()
        let pin = try #require(before.context.requests[child.run.id])
        try #require(pin.queuedAfter == parent.run.id && pin.queueHistoryRevision != nil)
        let chat = try #require(before.app.chats.first { $0.id == f.chat.id })
        try #require(chat.messages.contains { $0.id == parent.run.id && $0.text == marker })
        let index = try #require(chat.messages.firstIndex { $0.id == child.origin })
        let history = ChatHistory(before, chat: chat, before: index, work: child.run, local: true)
        let eligible = (history.earlier + history.recent).contains { $0.id == parent.run.id }
        #expect(eligible == readable)
        if scenario == .search || scenario == .searchable {
            let base = try ChatContextPreparation.prepare(work: child.run, model: f.model, snapshot: before)
            var probe = try await TurnSession(pin, latest: fixedState(before), work: child.run, model: f.model,
                registry: registry, base: base, componentStore: store, componentHost: f.service.host)
            let menu = try probe.plan(.lookup, model: f.model).input.reviewableText()
            #expect(menu.contains("search_memory(query)"))
        }
        let messages = try await run(child, answer: "A synthetic reply.", on: service)
        if scenario == .amended { #expect(messages.last?.userUpdates.contains(update) == true) }
        if scenario == .inline { #expect(messages.last?.currentMessage.text == scenario.request) }
        let delivered = try messages.contains { try $0.reviewableText().contains(marker) }
        #expect(delivered == readable)
        if let sibling {
            // Both queued tasks name the same withheld parent. The later
            // question nevertheless has a readable immediate predecessor.
            #expect(!history.previousUnavailable)
            #expect(history.recent.contains { $0.id == sibling.queuedTaskID })
            #expect(messages.last?.history.contains { $0.text == independent && $0.role == .assistant } == true)
        }
        let state = await service.store.snapshot()
        let trace = try #require(state.context.traces[child.run.id])
        let calls = state.context.calls.values.filter { $0.taskID == child.run.id && $0.dispatchedAt != nil }
        #expect(messages.count == calls.count && calls.count == trace.calls)
        let other = try #require(state.chatState(for: f.owner).chats.first { $0.id == f.chat.id })
        let reply = try #require(other.messages.first { $0.id == child.run.id && $0.role == .assistant })
        #expect(!reply.text.isEmpty && !reply.text.contains(marker))
        if !readable && scenario != .revoked {
            let page = try await service.operationDetails(parent.run.id, device: f.peer)
            #expect(page.entries.map(\.action) == [.inspect])
            #expect(page.entries.map(\.status) == [.verified])
        }
        let progress = try await service.taskProgress(child.run.id, after: 0, deviceID: f.peer)
        let asked = progress.summary?.reason == .insufficientEvidence && progress.summary?.missing == 1
        print("queueEvidence \(scenario.rawValue) eligible=\(eligible) delivered=\(delivered) gap=\(history.previousUnavailable) calls=\(calls.count) sources=\(trace.sources.count) missing=\(asked)")
        if scenario.needsMaterial {
            #expect(history.previousUnavailable)
            #expect(calls.isEmpty)
            #expect(trace.restricted && trace.sources.isEmpty)
            #expect(asked && progress.summary?.verified == 0)
            let chinese = scenario == .dependent || scenario == .revoked
            #expect(reply.text.contains(chinese ? "操作详情" : "operation details"))
            #expect(!reply.text.contains("37") && !reply.text.contains("QA73"))
            #expect(state.chatState(for: f.peer).chatFollowUps.contains {
                $0.queuedTaskID == child.run.id && $0.taskID == parent.run.id && $0.originMessageID == parent.origin
            })
        } else {
            #expect(calls.contains { $0.purpose == .reply && $0.receivedAt != nil })
        }
    }
}
#endif
