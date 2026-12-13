import AidesCore
import Foundation
import Vapor

extension AidesService {
    func cancelTask(_ id: UUID) async throws -> AppState {
        let (app, wasRunning) = try await store.update { state in
            let running = try state.cancelReply(id)
            return (state.chatState, running)
        }
        if wasRunning { await jobs.cancel(id) }
        return app
    }

    func resumeTask(_ id: UUID, after sequence: Int? = nil, deviceID: UUID? = nil) async throws -> AppState {
        try await store.checkedUpdate(check: { state, tx in
            if let deviceID { try state.requirePairedDevice(deviceID) }
            let ledger = TaskLedger(tx)
            let summary = try ledger.summary(id)
            // Legacy callers may retry the initial wait. An unversioned request
            // can never acknowledge a *subsequent* interruption of this task.
            if let sequence {
                guard let current = summary?.display, current.status == .waiting, current.sequence == sequence,
                      current.workspaceID == state.workspaceID, current.originMessageID == state.replyMessages[id] else {
                    throw Abort(.conflict, reason: "The reply changed. Refresh its progress before continuing.")
                }
            } else if (summary?.waits ?? 0) > 1 {
                throw Abort(.conflict, reason: "Refresh this reply in a client that supports versioned retry.")
            }
            if let summary, let attempt = summary.display.attemptID,
               let work = state.app.tasks.first(where: { $0.id == id }) {
                let owner = AttemptToken(workspaceID: summary.display.workspaceID, taskID: id, attemptID: attempt)
                let claim = ClaimedReply(owner: owner, work: work, chatID: summary.display.chatID,
                                         origin: summary.display.originMessageID, reviewModelID: state.app.settings.reviewModelID)
                do { _ = try ledger.checkpoint(claim) }
                catch { throw Abort(.conflict, reason: "Saved progress is invalid. Review and send a new message.") }
            }
        }) { state in
            guard let index = state.app.tasks.firstIndex(where: { $0.id == id && state.isReply($0) }) else {
                throw Abort(.notFound)
            }
            let reply = state.app.tasks[index]
            guard reply.status == .waiting,
                  state.app.chats.contains(where: { $0.id == reply.chatID && $0.archivedAt == nil }) else {
                throw Abort(.conflict, reason: "Only interrupted replies in active chats can be retried.")
            }
            guard let model = state.app.models.first(where: { $0.id == reply.modelID }),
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
            state.app.tasks[index].status = .queued
            state.app.tasks[index].error = nil
            state.app.tasks[index].updatedAt = .now
            state.revise()
            return state.chatState
        }
    }

    func rebindTaskModel(_ id: UUID, to modelID: UUID) async throws -> AppState {
        try await change { state in
            guard let index = state.app.tasks.firstIndex(where: { $0.id == id && state.isReply($0) }) else {
                throw Abort(.notFound)
            }
            let reply = state.app.tasks[index]
            guard reply.status == .waiting,
                  state.app.models.contains(where: { $0.id == reply.modelID && $0.needsMLXReplacement }),
                  state.app.models.contains(where: { $0.id == modelID && $0.supportsLocalFiles }) else {
                throw Abort(.conflict, reason: "This reply cannot be rebound to the selected MLX model.")
            }
            state.app.tasks[index].modelID = modelID
            state.app.tasks[index].approvedCloud = false
            state.app.tasks[index].error = "The replacement model is ready. Retry to continue."
            state.app.tasks[index].updatedAt = .now
        }
    }
}
