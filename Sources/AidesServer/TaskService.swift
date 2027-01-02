import AidesCore
import Foundation
import Vapor

extension AidesService {
    func startHandoff(_ id: UUID, input: HandoffStart, deviceID: UUID) async throws -> AppState {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        _ = try await gateway.startHandoff(id, deviceID: deviceID, modelID: input.route.modelID,
                                           approveCloud: input.approveCloud, expectedRoute: input.route, store: store)
        return try await state(deviceID: deviceID)
    }

    func cancelTask(_ id: UUID, deviceID: UUID) async throws -> AppState {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let (app, wasRunning) = try await store.cancelWithReceipt(id, gateway: gateway, deviceID: deviceID)
        if wasRunning { await jobs.cancel(id) }
        return app
    }

    func resumeTask(_ id: UUID, after sequence: Int? = nil, deviceID: UUID? = nil) async throws -> AppState {
        try await store.checkedUpdate(check: { state, tx in
            if let deviceID { try state.requirePairedDevice(deviceID) }
            guard !state.retryRequiresNewMessage(id),
                  !state.runs.contains(where: { $0.id == id && $0.hostReview?.status == .unknown }),
                  state.context.requests[id]?.homeResearch == nil else { throw Abort(.conflict) }
            let ledger = TaskLedger(tx)
            let summary = try ledger.summary(id)
            if state.context.requests[id]?.requiresFreshTeamReview == true, summary?.subagentAttempt != nil {
                throw Abort(.conflict)
            }
            guard !state.runs.contains(where: { $0.id == id && ["componentApproval","componentUnknown"].contains($0.error) }) else {
                throw Abort(.conflict, reason: "Review this component action and its status in task details.")
            }
            if let run = state.runs.first(where: { $0.id == id }),
               run.handoffID != nil || state.handoff(forTargetTask: id) != nil {
                guard deviceID != nil, sequence != nil, let record = state.handoff(forTargetTask: id),
                      state.mayResumeHandoff(record, run: run) else {
                    throw Abort(.conflict, reason: "Check the recorded outcome before continuing this request.")
                }
            }
            if let run = state.runs.first(where: { $0.id == id }), run.operationSeal != nil {
                let book = try ledger.operations(run, in: state)
                guard sequence != nil, deviceID != nil, let plan = state.context.requests[id]?.projectWork,
                      book.canStart(in: plan),
                      ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1"
                else { throw Abort(.conflict) }
                if let entry = book.current {
                    switch entry.status {
                    case .pending, .failed, .denied: throw Abort(.conflict)
                    case .unknown where entry.operation.action != .createReport: throw Abort(.conflict)
                    case .approved:
                        guard let actor = entry.approver, let expiry = entry.expires, expiry > .now
                        else { throw Abort(.conflict) }
                        try state.requirePairedDevice(actor)
                    default: break
                    }
                }
            }
            // Legacy callers may retry the initial wait. An unversioned request
            // can never acknowledge a *subsequent* interruption of this task.
            if let sequence {
                guard let current = summary?.display, current.status == .waiting, current.sequence == sequence,
                      current.workspaceID == state.workspaceID, current.originMessageID == state.runs.first(where: { $0.id == id })?.inputMessageID else {
                    throw Abort(.conflict, reason: "The reply changed. Refresh its progress before continuing.")
                }
            } else if (summary?.waits ?? 0) > 1 {
                throw Abort(.conflict, reason: "Refresh this reply in a client that supports versioned retry.")
            }
            if let summary, let attempt = summary.display.attemptID,
               let work = state.runs.first(where: { $0.id == id }) {
                let owner = AttemptToken(workspaceID: summary.display.workspaceID, taskID: id, attemptID: attempt)
                guard work.chatID == summary.display.chatID, work.inputMessageID == summary.display.originMessageID,
                      work.id == summary.display.taskID, state.attemptID(for: id) == attempt else {
                    throw Abort(.conflict, reason: "The reply changed. Refresh before continuing.")
                }
                let claim = ClaimedReply(owner: owner, run: work, reviewModelID: state.app.settings.reviewModelID)
                do { _ = try ledger.resumeCheckpoint(claim, in: state) }
                catch { throw Abort(.conflict, reason: "Saved progress is invalid. Review and send a new message.") }
            }
        }) { state in
            guard let index = state.runs.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound)
            }
            let reply = state.runs[index]
            guard reply.status == .waiting,
                  state.app.chats.contains(where: { $0.id == reply.chatID && $0.archivedAt == nil }) else {
                throw Abort(.conflict, reason: "Only interrupted replies in active chats can be retried.")
            }
            guard !reply.requiresFreshSelection else {
                throw Abort(.conflict, reason: RunSummary.reselectModelAndSources)
            }
            guard let model = state.replyProfile(for: reply),
                  state.app.canUse(model, interactively: true) else {
                if state.app.models.contains(where: { $0.id == reply.modelID && $0.needsMLXReplacement }) {
                    throw Abort(.conflict, reason: LocalModelMigration.required)
                }
                throw Abort(.conflict, reason: "The original model is unavailable. Send a new message to use another model.")
            }
            guard model.kind.isLocal || reply.approvedCloud else {
                throw Abort(.conflict, reason: "Send a new message to authorize the selected cloud model.")
            }
            guard state.context.requests[id]?.needsNewApproval != true,
                  (try? state.validateRequest(reply, model: model)) != nil else {
                throw Abort(.conflict, reason: "Context or authorization changed. Review your selection and send a new message.")
            }
            state.context.replyRevision = state.app.revision + 1
            state.transitionRun(at: index, to: .queued)
            state.runs[index].error = nil
            state.runs[index].updatedAt = .now
            state.revise()
            return state.chatState(for: deviceID)
        }
    }

    func rebindTaskModel(_ id: UUID, to modelID: UUID, deviceID: UUID) async throws -> AppState {
        try await change(deviceID: deviceID) { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.runs.firstIndex(where: { $0.id == id }) else {
                throw Abort(.notFound)
            }
            let reply = state.runs[index]
            guard state.context.requests[id]?.usesPreferredName != true, reply.status == .waiting, reply.authority == .historic,
                  state.app.models.contains(where: { $0.id == reply.modelID && $0.needsMLXReplacement }),
                  state.app.models.contains(where: { $0.id == modelID && $0.supportsLocalFiles }) else {
                throw Abort(.conflict, reason: "This reply cannot be rebound to the selected MLX model.")
            }
            state.runs[index].modelID = modelID
            state.runs[index].approvedCloud = false
            state.runs[index].error = reply.requiresFreshSelection
                ? RunSummary.reselectModelAndSources : "The replacement model is ready. Retry to continue."
            state.runs[index].updatedAt = .now
        }
    }
}

private extension StateStore where State == ServerState {
    /// An actor turn with no suspension point fences cancellation against native
    /// creates. Probe a possible effect outside SQLite, then save any matching
    /// receipt in the same transaction as cancellation. Never reissue a create.
    func cancelWithReceipt(_ id: UUID, gateway: OperationGateway, deviceID: UUID) throws -> (AppState, Bool) {
        try snapshot().requirePairedDevice(deviceID)
        func observedCreate() throws -> OperationEntry? {
            let state = snapshot()
            guard let run = state.runs.first(where: { $0.id == id }),
                  run.status == .running || run.status == .waiting,
                  let pin = state.context.requests[id], pin.projectWork != nil else { return nil }
            let book = try inspect { _, tx in try TaskLedger(tx).operations(run, in: state) }
            guard let prior = book.current, prior.operation.action == .createReport,
                  prior.status == .dispatched || prior.status == .unknown else { return nil }
            let proposal = try gateway.proposal(prior.operation, pin: pin, book: book, state: state,
                                                checkingApproval: run.status == .waiting ? pin.deviceID : nil)
            return try gateway.reconcile(proposal, prior: prior)
        }
        let recovered = try? observedCreate()
        return try checkedUpdate(check: { state, tx in
            guard let recovered, let plan = state.context.requests[id]?.projectWork,
                  let run = state.runs.first(where: { $0.id == id }) else { return }
            let ledger = TaskLedger(tx)
            var book = try ledger.operations(run, in: state)
            try book.set(recovered, in: plan)
            try ledger.saveOperations(book)
        }) { state in
            try state.requirePairedDevice(deviceID)
            let wasRunning = try state.cancelReply(id)
            return (state.chatState(for: deviceID), wasRunning)
        }
    }
}
