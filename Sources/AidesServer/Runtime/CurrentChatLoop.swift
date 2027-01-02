import AidesCore
import AidesExecution
import Foundation
import Synchronization

extension ChatBrowseLoop {
    /// A reviewed slice of this chat replaces ordinary discovery for the
    /// entire turn. Never fall back to automatic history or another reader.
    func currentChat(_ pin: ContextRequest, in state: ServerState, grant: ChatBrowseGrant,
                     clock: LookupClock = LookupClock()) async throws {
        guard model.kind == .chatGPT, claim.run.approvedCloud, !claim.isHomeResearch,
              pin.taskID == claim.run.id, pin.attemptID == claim.owner.attemptID,
              pin.permitsContinuedPlanning,
              pin.selection?.permitsChatBrowse == true, pin.selection?.chatBrowse == grant,
              grant.chats.count == 1, let selected = grant.chats.first, selected.chat == claim.chatID
        else { throw ObsoleteAttempt() }
        // Reuse only identical ordinary-text classifications within this one
        // reviewed reply. Resolve the signed window anew at each checkpoint.
        try await HistoryClassification.$current.withValue(HistoryClassification()) {
            guard let question = state.app.chats.first(where: { $0.id == claim.chatID })?.messages.last,
                  question.id == pin.origin, claim.run.matches(question) else { throw ObsoleteAttempt() }
            try await readCurrentChat(pin, in: state, grant: grant, selected: selected, clock: clock)
        }
    }

    private func readCurrentChat(_ pin: ContextRequest, in state: ServerState,
                                 grant: ChatBrowseGrant, selected: ChatBrowseSelection, clock: LookupClock) async throws {
        let offer = try ChatReadAccess.offer(task: pin.taskID, firstUser: selected.firstUser,
                                             lastReply: selected.lastReply, in: state)
        let approval = ChatReadAccess.Approval(version: 1, id: grant.id, offer: offer)
        // Only this attempt can supply the lookup response paired with a
        // frame. Durable call records prevent binding anew after interruption.
        let accounts = Mutex<[UUID: ChatReadFrame.Account]>([:])
        @Sendable func snapshot(_ live: ServerState) throws -> ChatReadAccess.Snapshot {
            _ = try claim.index(in: live)
            guard let request = live.context.requests[claim.run.id], request.needsNewApproval != true,
                  request.selection?.chatBrowse == grant, grant.offer == live.agentToolOffer(for: request.deviceID),
                  let chat = live.app.chats.first(where: { $0.id == selected.chat }),
                  ChatBrowseSelection(chat: chat, firstUser: selected.firstUser,
                                      lastReply: selected.lastReply, in: live.app) == selected
            else { throw ObsoleteAttempt() }
            return .init(state: live, approval: approval, accounts: accounts.withLock { $0 })
        }
        // The reader can represent gaps in a synthetic window. A submitted
        // selection must qualify in full; subsequent checks pin the same pairs.
        let initial = try ChatReadAccess.resolve(approval, in: snapshot(state))
        guard !initial.hasGaps, initial.pairs.count == selected.turns else { throw ObsoleteAttempt() }
        let reader = try await ChatReader.bind(gateway: OperationGateway(registry: registry), store: gateway.store) {
            try snapshot(await gateway.store.snapshot())
        }
        func policy(for frame: ChatReadFrame) -> DispatchPolicy {
            DispatchPolicy(claim: claim, model: model, plan: frame.plan, registry: registry,
                           browseCheck: { live, committing in
                try frame.validate(frame.plan, in: snapshot(live), committingReply: committing)
            })
        }

        let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: clock, useLoop: true)
        while true {
            try Task.checkCancellation()
            let frame = try await reader.menu()
            let until = clock.now() + LookupLimits.callDuration
            var dispatch = policy(for: frame)
            dispatch.timeLookup(until: until, clock: clock, continuing: pin.permitsContinuedPlanning)
            let call = try await preparation.lookup(dispatch, deadline: until)
            try await gateway.account(call, owner: claim.owner)
            try dispatch.checkDeadline()
            let account = try frame.account(call)
            accounts.withLock { $0[call.id] = account }
            let receipt = try await reader.read(call)
            if receipt.finished { break }
        }

        let answer = try await reader.handoff(.reply)
        let dispatch = try policy(for: answer).metered(in: await gateway.store.snapshot())
        let call = try await gateway.invoke(dispatch)
        do {
            guard call.output.functionCall == nil, !call.output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw ModelExecutionError.unexpectedResponse }
            try await gateway.store.update { live in
                try dispatch.validate(live, committingBrowseReply: call.id)
                var trace = dispatch.plan.trace
                trace.inputTokens = preparation.lookupUsage(in: live).inputTokens
                try live.completeReply(claim, model: model, result: call, trace: trace)
            }
        } catch {
            // Losing approval after handoff invalidates the answer, not its usage.
            try? await gateway.account(call, owner: claim.owner)
            throw error
        }
    }
}
