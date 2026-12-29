#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Exercise the authenticated in-process routes up to the dispatch boundary.
/// Only the first turn receives a synthetic result. No model is loaded.
struct LocalSoloCompatibilityTests {
    enum Scenario: CaseIterable, Sendable {
        case ordinary, local, onDevice, attachment, messageOnly

        var endpoint: String {
            switch self {
            case .ordinary: "messages"
            case .local, .onDevice: "local-reply"
            case .attachment: "attachment-messages"
            case .messageOnly: "message-only"
            }
        }
    }

    private static func prepare(_ claim: ClaimedReply, model: ModelProfile, service: AidesService) async throws
        -> (ContextRequest, ModelContext, ContextPlan) {
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        try pin.validateFormat()
        try #require(!pin.permitsSubagents && pin.basis?.subagentVersion == nil)
        #expect(pin.connectionID == nil && !claim.run.approvedCloud && pin.modelID == model.id)
        #expect(pin.projectWork == nil && pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                         model: model, registry: registry, base: base)
        let plan = try turn.plan(.reply, model: model)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try policy.validate(state)
        try policy.validateMaterial(state)
        #expect(plan.input.localOnly && policy.subagent == nil && plan.inlineComparison == nil)
        #expect(!plan.input.applicationInstructions.contains("\"spawn\""))
        #expect(plan.input.blocks.allSatisfy { $0.citation != "job" && $0.citation != "checks" })
        return (pin, base, plan)
    }

    @Test(arguments: Scenario.allCases)
    func localHistoryAndExplicitBoundaries(_ scenario: Scenario) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Synthetic")
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            let chat = Chat(title: "Exhibition", role: .task)
            let preference = "Use short sentences. StyleQ42."
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.app.settings.preference = preference
                state.app.settings.preferenceRevision += 1
                state.revise()
            }
            let initial = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: initial.app))
            func message(_ text: String, file: ChatFileAttachment? = nil) -> NewMessage {
                NewMessage(text: text, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                           computerObservation: nil, attachments: file.map { [$0] }, toolkitResourceID: nil,
                           toolkitMailAccountID: nil, expectedRoute: route, requestID: UUID())
            }
            func post(_ group: String, _ action: String, _ input: NewMessage) async throws -> HTTPStatus {
                let path = "/api/v1/\(group)/\(chat.id)/\(action)"
                let payload = try AppJSON.encoder().encode(input)
                return try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: payload).status
            }

            // Give the history pair real origin, attempt, receipt and reply identities.
            let earlier = "Our exhibition opens in the Amber42 gallery."
            let answer = "The invitation will also mention the Cedar87 entrance."
            try #require(try await post("chats", "messages", message(earlier)) == .ok)
            let seed = try #require(try await service.store.claimQueuedReply())
            let (_, _, prior) = try await Self.prepare(seed, model: model, service: service)
            let result = CallResult(id: UUID(), output: .init(text: answer, inputTokens: 9, outputTokens: 7))
            try await service.store.update { state in
                try state.reserveCall(result.id, for: seed, purpose: .reply, modelID: model.id)
                state.context.calls[result.id]?.dispatchedAt = .now
                try state.completeReply(seed, model: model, result: result, trace: prior.trace, history: prior.input.history)
            }

            let ready = await service.store.snapshot()
            let file = ChatFileAttachment(name: "hours.txt", text: "Doors open at 6 pm. OpeningX73.")
            let prompt = "Write a brief invitation to our exhibition including the gallery and entrance."
            let text = scenario == .onDevice ? "只在本机处理。" + prompt : prompt
            if scenario == .onDevice { #expect(CloudDeliveryRestriction.applies(to: text)) }
            var input = message(text, file: scenario == .attachment ? file : nil)
            var selection = TurnSelection(revision: try #require(ready.contextRevision))
            selection.modelID = model.id
            selection.preferenceRevision = ready.app.settings.preferenceRevision
            if scenario == .messageOnly {
                selection.messageOnly = true
                input.selection = selection
            }

            if scenario == .local {
                var shared = input
                selection.lookup = true
                selection.subagents = true
                selection.sharedSubagentInput = SharedSubagentInput(text)
                shared.selection = selection
                var targeted = input
                targeted.targetDevice = sender.deviceID
                var operation = input
                operation.operation = ProjectIntent(binding: UUID(), policy: nil, runCheck: true)
                for invalid in [shared, targeted, operation] {
                    #expect(try await post("chats", "local-reply", invalid) == .badRequest)
                }
            }
            if scenario == .attachment || scenario == .messageOnly {
                #expect(try await post("chats", "local-reply", input) == .badRequest)
                #expect(try await post("threads", "messages", input) == .badRequest)
            }
            let before = await service.store.snapshot()
            #expect(before.runs.map(\.id) == [seed.run.id] && before.app.revision == ready.app.revision)
            #expect(before.pendingChatAttachments?.isEmpty != false)
            let first = scenario == .onDevice ? "threads" : "chats"
            let retry = first == "threads" ? "chats" : "threads"
            try #require(try await post(first, scenario.endpoint, input) == .ok)
            try #require(try await post(retry, scenario.endpoint, input) == .ok)
            let claim = try #require(try await service.store.claimQueuedReply())
            let (pin, base, plan) = try await Self.prepare(claim, model: model, service: service)
            let current = await service.store.snapshot()
            #expect(current.runs.map(\.id) == [seed.run.id, claim.run.id])
            #expect(claim.run.submissionID == input.requestID)
            #expect(current.context.calls.count == 1 && current.context.calls[result.id]?.receivedAt != nil)
            #expect(current.app.chats.first?.messages.map(\.text) == [earlier, answer, text])
            #expect(plan.input.currentMessage.text == text && plan.input.currentMessage.sourceMessageID == claim.origin)
            let wire = try plan.input.reviewableText()
            if scenario == .messageOnly {
                #expect(pin.selection?.messageOnly == true && pin.basis?.recall == .excluded)
                #expect(base.history.isEmpty && plan.input.history.isEmpty && plan.input.preference == nil)
                #expect(!wire.contains("Amber42") && !wire.contains("Cedar87") && !wire.contains("StyleQ42"))
            } else {
                #expect(pin.selection == nil)
                if scenario != .attachment {
                    #expect(pin.basis?.isolated == false && plan.input.preference?.text == preference)
                    for prepared in [base, plan.input] {
                        #expect(prepared.history.compactMap(\.sourceMessageID) == [seed.origin, seed.run.id])
                        #expect(prepared.history.map(\.text) == [earlier, answer])
                    }
                    #expect(wire.contains("Amber42") && wire.contains("Cedar87"))
                }
            }
            if scenario == .attachment {
                #expect(plan.input.attachments.map(\.id) == [file.id] && wire.contains("OpeningX73"))
                #expect(current.pendingChatAttachments?[claim.run.id]?.deviceID == sender.deviceID)
            } else {
                #expect(plan.input.attachments.isEmpty && !wire.contains("OpeningX73"))
            }
            await #expect(throws: ObsoleteAttempt.self) {
                let child = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .message)
                try await service.store.updateSubagent(claim, event: .spawn([child]))
            }
            #expect(try await service.store.subagents(claim).isEmpty)
        }
    }
}
#endif
