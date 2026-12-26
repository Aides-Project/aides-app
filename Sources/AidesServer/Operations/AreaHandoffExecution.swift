import AidesCore
import Foundation

/// Host-only routing. An owning chat consumes its own queue slot and frozen
/// request. Neither chat history nor a model reply can choose a different action.
struct AreaHandoffExecution: Sendable {
    let claim: ClaimedReply
    let gateway: ModelGateway
    let operations: OperationGateway
    let delivery: ComponentDelivery
    var store: StateStore<ServerState> { gateway.store }

    static func run(_ claim: ClaimedReply, gateway: ModelGateway, registry: ComponentRegistry,
                    delivery: ComponentDelivery = .init()) async throws -> WorkStatus {
        try await Self(claim: claim, gateway: gateway, operations: OperationGateway(registry: registry),
                       delivery: delivery).execute()
    }

    private func execute() async throws -> WorkStatus {
        do {
            try Task.checkCancellation()
            let state = await store.snapshot()
            guard let request = state.context.requests[claim.run.id] else { throw ComponentAdapterError.denied }
            _ = try operations.policy.scope(for: request, in: state)
            let record = try state.checkedHandoff(for: claim)
            try Self.checkSource(record, in: state)
            let receipt = try await perform(record, request: request)
            if record.proposal.action.calendar { return .completed }
            try await store.update { current in
                if current.handoff(forTargetTask: claim.run.id)?.status == .completed {
                    guard current.handoff(forTargetTask: claim.run.id)?.receipt == receipt else { throw ObsoleteAttempt() }
                    return
                }
                _ = try claim.index(in: current)
                try current.completeAreaHandoff(request, receipt: receipt)
                current.revise()
            }
            return .completed
        } catch is ApprovalWait {
            return .waiting
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Even an invalid record must not strand the queue. Never let a
            // stale attempt update the status of a newer attempt or retry a
            // dispatched write whose result was lost.
            let uncertain = error is UnconfirmedEffect
            return try await store.update { state in
                if let record = state.handoff(forTargetTask: claim.run.id), record.status == .completed,
                   record.receipt != nil { return .completed }
                _ = try claim.index(in: state)
                let pending = state.agentReceipts(claim.run.id).first { ["dispatching", "unknown"].contains($0.1["status"]?.text) }
                let unknown = uncertain || pending != nil
                try state.stopReply(claim, status: .failed, reason: unknown ? "componentUnknown" : "handoffInvalid")
                if let record = state.handoff(forTargetTask: claim.run.id), record.status.mayExecute,
                   record.id == claim.run.handoffID, record.workspaceID == state.workspaceID {
                    try state.updateHandoff(for: claim.run.id, status: unknown ? .unknown : .failed, receipt: pending?.0)
                }
                return .failed
            }
        }
    }

    private func perform(_ record: AreaHandoffRecord, request: ContextRequest) async throws -> UUID {
        switch record.proposal.action {
        case .shiftEvent, .addTravelEvent: return try await CalendarHandoff.execute(self, record: record, request: request)
        case .markRead: return try await MailHandoff.execute(self, record: record, request: request)
        case .rename: return try await FileHandoff.execute(self, record: record, request: request)
        case .pauseRule: return try await RuleHandoff.execute(self, record: record, request: request)
        }
    }

    static func checkSource(_ record: AreaHandoffRecord, in state: ServerState) throws {
        guard state.context.mail[record.sourceTaskID] == nil,
              let pin = state.context.requests[record.sourceTaskID],
              pin.handoffDigest == nil, pin.needsNewApproval != true,
              let work = state.runs.first(where: { $0.id == record.sourceTaskID }),
              let model = state.app.models.first(where: { $0.id == pin.modelID }),
              record.proposal.action.kind == record.proposal.source.kind,
              try state.workspaceHandoffIntent(pin).action == record.proposal.action
        else { throw ComponentAdapterError.denied }
        try state.validateRequest(work, model: model)
    }

    /// Repeated at review, approval and dispatch, including inside the final
    /// local write transaction. No general agent tools on a delegated turn.
    static func check(_ request: ContextRequest, binding: ComponentBinding, payload: CJ, id: UUID,
                      in state: ServerState) throws {
        guard let attempt = request.attemptID, let run = state.runs.first(where: { $0.id == request.taskID }),
              let digest = request.handoffDigest, run.handoffDigest == digest, request.projectWork == nil,
              request.deviceID == state.context.requests[run.id]?.deviceID else { throw ComponentAdapterError.denied }
        let owner = AttemptToken(workspaceID: request.scope.workspaceID, taskID: request.taskID, attemptID: attempt)
        let claim = ClaimedReply(owner: owner, run: run, reviewModelID: request.reviewModelID)
        let record = try state.checkedHandoff(for: claim)
        try checkSource(record, in: state)
        switch record.proposal.action {
        case .shiftEvent, .addTravelEvent:
            let move = try CalendarHandoff(record, binding: binding, request: request, in: state)
            try move.check(payload: payload, id: id, request: request, binding: binding, in: state)
        case .markRead:
            try MailHandoff.check(record, request: request, binding: binding, payload: payload, id: id, in: state)
        case .rename:
            try FileHandoff.check(record, request: request, binding: binding, payload: payload, id: id, in: state)
        case .pauseRule: throw ComponentAdapterError.denied
        }
    }
}

extension ServerState {
    /// Called only after a verified operation receipt. The calendar transaction
    /// commits the row, receipt, both statuses and the safe reply together.
    mutating func completeAreaHandoff(_ request: ContextRequest, receipt: UUID) throws {
        guard let record = handoff(forTargetTask: request.taskID), record.status.mayExecute,
              let run = runs.firstIndex(where: { $0.id == request.taskID && $0.status == .running }),
              runs[run].handoffID == record.id, runs[run].handoffDigest == (try record.digest()),
              context.requests[request.taskID]?.attemptID == request.attemptID,
              let chat = app.chats.firstIndex(where: { $0.id == record.targetChatID }),
              let origin = app.chats[chat].messages.firstIndex(where: runs[run].matches),
              !app.chats[chat].messages.contains(where: { $0.id == request.taskID }) else { throw ObsoleteAttempt() }
        let input = app.chats[chat].messages[origin]
        let chinese = input.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let reply = Message(chinese ? "请求已完成。" : "Request completed.", role: .assistant, id: request.taskID)
        app.chats[chat].messages.insert(reply, at: origin + 1)
        var trace = ContextTrace()
        trace.restricted = true
        trace.completedAtRevision = app.revision + 1
        context.traces[request.taskID] = trace
        try updateHandoff(for: request.taskID, status: .completed, receipt: receipt)
        transitionRun(at: run, to: .completed)
        runs[run].updatedAt = .now
        discardChatAttachments(for: request.taskID)
    }
}
