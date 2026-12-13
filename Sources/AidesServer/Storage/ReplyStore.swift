import AidesCore
import AidesExecution
import Foundation
import Vapor

struct ClaimedReply: Sendable {
    let owner: AttemptToken
    let work: WorkItem
    let chatID: UUID
    let origin: UUID
    let reviewModelID: UUID?

    func index(in state: ServerState, status: WorkStatus = .running) throws -> Int {
        guard state.workspaceID == owner.workspaceID,
              state.attemptID(for: work.id) == owner.attemptID, work.id == owner.taskID,
              let index = state.app.tasks.firstIndex(where: { $0.id == work.id && $0.status == status }) else {
            throw ObsoleteAttempt()
        }
        return index
    }

    func validate(in state: ServerState, model: ModelProfile, status: WorkStatus = .running) throws {
        let task = state.app.tasks[try index(in: state, status: status)]
        guard state.replyMessages[work.id] == origin, task.chatID == chatID, task.modelID == model.id,
              task.instruction == work.instruction, task.approvedCloud == work.approvedCloud,
              state.app.settings.reviewModelID == reviewModelID,
              let chat = state.app.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }),
              chat.messages.contains(where: { $0.id == origin && $0.role == .user && $0.text == work.instruction }),
              let current = state.app.models.first(where: { $0.id == model.id }),
              TaskBasis.Model(current) == TaskBasis.Model(model), state.app.canUse(current, interactively: true),
              task.cloudCredentialRevision == work.cloudCredentialRevision,
              task.cloudPreferenceRevision == work.cloudPreferenceRevision,
              work.cloudCredentialRevision == state.app.cloudConnection(for: current)?.credentialRevision,
              model.kind.isLocal || (task.approvedCloud && (task.cloudPreferenceRevision == nil ||
                  task.cloudPreferenceRevision == state.app.settings.preferenceRevision)) else {
            throw StorageError("The original message, model or approval changed. Send a new message.")
        }
        try state.validateRequest(work, model: model)
    }
}

struct ObsoleteAttempt: Error {}

struct CallResult: Sendable {
    let id: UUID
    let output: ModelOutput
}

extension ServerState {
    func attemptID(for task: UUID) -> UUID? {
        if let request = context.requests[task] { return request.attemptID }
        return legacyAttempts?[task]
    }

    mutating func claimReply() throws -> ClaimedReply? {
        guard let workspaceID, !app.tasks.contains(where: { isReply($0) && $0.status == .running }),
              let index = app.tasks.firstIndex(where: { isReply($0) && $0.status == .queued }),
              let chatID = app.tasks[index].chatID, let origin = replyMessages[app.tasks[index].id] else { return nil }
        let owner = AttemptToken(workspaceID: workspaceID, taskID: app.tasks[index].id, attemptID: UUID())
        if context.requests[owner.taskID] != nil {
            context.requests[owner.taskID]?.attemptID = owner.attemptID
        } else {
            if legacyAttempts == nil { legacyAttempts = [:] }
            legacyAttempts?[owner.taskID] = owner.attemptID
        }
        app.tasks[index].status = .running
        app.tasks[index].updatedAt = .now
        app.tasks[index].error = nil
        context.replyRevision = app.revision + 1
        revise()
        return .init(owner: owner, work: app.tasks[index], chatID: chatID, origin: origin,
                     reviewModelID: app.settings.reviewModelID)
    }

    func consumedLookups(for task: UUID) -> Int {
        let dispatched = context.calls.values.lazy.filter {
            $0.taskID == task && $0.purpose == .lookup && $0.dispatchedAt != nil
        }.count
        return max(context.requests[task]?.lookupCount ?? 0, dispatched)
    }

    /// Only run inside the state store after the provider has encoded the HTTP
    /// request or MLX has fitted the template. An uncertain handoff costs one slot.
    mutating func reserveCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose, modelID: UUID,
                              reviewing: ContextPurpose? = nil) throws {
        try Task.checkCancellation()
        guard context.calls[id] == nil else { throw ObsoleteAttempt() }
        let operation = reviewing ?? purpose
        let status: WorkStatus = operation == .title || operation == .extraction ? .completed : .running
        _ = try claim.index(in: self, status: status)
        if purpose == .lookup {
            let spent = consumedLookups(for: claim.work.id)
            guard var pin = context.requests[claim.work.id], (0..<3).contains(spent),
                  pin.selection?.lookup == true || app.models.contains(where: { $0.id == modelID && $0.kind.isLocal })
            else { throw StorageError("Lookup permission expired or the three-call limit was reached.") }
            pin.lookupCount = spent + 1
            context.requests[claim.work.id] = pin
        }
        context.calls[id] = .init(owner: claim.owner, purpose: purpose, modelID: modelID)
    }

    /// The call may finish after cancellation. Account once, without adopting its text.
    @discardableResult
    mutating func receive(_ result: CallResult, for owner: AttemptToken) -> Bool {
        guard workspaceID == owner.workspaceID, var record = context.calls[result.id],
              record.taskID == owner.taskID, record.attemptID == owner.attemptID,
              record.dispatchedAt != nil, record.receivedAt == nil else { return false }
        record.receivedAt = .now
        record.inputTokens = result.output.inputTokens
        record.outputTokens = result.output.outputTokens
        record.networkBytes = result.output.networkBytes
        context.calls[result.id] = record
        context.replyRevision = app.revision + 1
        app.metrics.requests += 1
        app.metrics.inputTokens += result.output.inputTokens ?? 0
        app.metrics.outputTokens += result.output.outputTokens ?? 0
        app.metrics.networkBytes += result.output.networkBytes
        return true
    }

    mutating func completeReply(_ claim: ClaimedReply, model: ModelProfile, result: CallResult,
                                trace: ContextTrace) throws {
        try Task.checkCancellation()
        try claim.validate(in: self, model: model)
        let index = try claim.index(in: self)
        let id = claim.work.id
        guard let chat = app.chats.firstIndex(where: { $0.id == claim.chatID }),
              let message = app.chats[chat].messages.firstIndex(where: { $0.id == claim.origin }),
              !app.chats[chat].messages.contains(where: { $0.id == id }),
              context.calls[result.id]?.purpose == .reply, context.calls[result.id]?.modelID == model.id,
              receive(result, for: claim.owner) else { throw ObsoleteAttempt() }
        app.tasks[index].status = .completed
        app.tasks[index].updatedAt = .now
        app.tasks[index].result = result.output.text
        app.chats[chat].messages.insert(Message(result.output.text, role: .assistant, id: id), at: message + 1)
        var saved = trace
        saved.inputTokens += result.output.inputTokens ?? 0
        saved.completedAtRevision = app.revision + 1
        saved.restricted = saved.restricted || pendingChatAttachments?[id] != nil
        context.traces[id] = saved
        indexCompletedTurn(claim.work)
        maintainMemory(claim.work)
        discardChatAttachments(for: id)
        context.replyRevision = app.revision + 1
        revise()
    }

    mutating func stopReply(_ claim: ClaimedReply, status: WorkStatus, reason: String, needsApproval: Bool = false) throws {
        guard status == .failed || status == .waiting else { throw ObsoleteAttempt() }
        let index = try claim.index(in: self)
        app.tasks[index].status = status
        app.tasks[index].updatedAt = .now
        app.tasks[index].error = reason
        if needsApproval { context.requests[claim.work.id]?.needsNewApproval = true }
        if status.isTerminal { discardChatAttachments(for: claim.work.id) }
        context.replyRevision = app.revision + 1
        revise()
    }

    mutating func cancelReply(_ id: UUID) throws -> Bool {
        guard let index = app.tasks.firstIndex(where: { $0.id == id && isReply($0) }) else { throw Abort(.notFound) }
        let reply = app.tasks[index]
        if reply.status == .cancelled { return false }
        guard !reply.status.isTerminal else { throw Abort(.conflict, reason: "The reply has already finished.") }
        app.tasks[index].status = .cancelled
        app.tasks[index].approvedCloud = false
        app.tasks[index].updatedAt = .now
        discardChatAttachments(for: id)
        context.replyRevision = app.revision + 1
        revise()
        return reply.status == .running
    }
}

extension StateStore where State == ServerState {
    func claimQueuedReply() throws -> ClaimedReply? {
        let current = snapshot()
        guard current.app.tasks.contains(where: { current.isReply($0) && $0.status == .queued }) else { return nil }
        return try update { try $0.claimReply() }
    }
}
