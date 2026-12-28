import AidesCore
import Foundation

/// Identifiers for revocation checks while a task path is paused. This is
/// private ledger metadata, never a candidate or a way to authorize a read.
struct HomeTaskHold: Codable, Equatable, Sendable {
    let object: String
    let task: UUID
    let attempt: UUID?
    let related: [UUID]
    let receipt: UUID?
    let event: UUID?
    let expires: Date?
    let dependency: Bool

    init?(_ item: HomeCandidate, in state: ServerState) {
        guard let id = item.taskID else { return nil }
        object = item.id
        task = id
        attempt = state.context.requests[id]?.attemptID
        related = item.relatedTasks
        receipt = item.receiptID
        event = item.kind == .meeting ? state.homeEventLinks?[id]?.id : nil
        expires = item.expiresAt
        dependency = item.kind == .dependency
    }

    func retained(in state: ServerState, now: Date) -> Bool {
        guard (expires ?? .distantFuture) > now,
              let run = state.homeRetainedRun(task), state.context.requests[task]?.attemptID == attempt,
              related.allSatisfy({ state.homeRetainedRun($0) != nil }) else { return false }
        if dependency {
            guard run.status == .completed, let target = related.first,
                  let record = state.handoff(forTargetTask: target), record.sourceTaskID == task,
                  record.status == .completed, let id = record.receipt,
                  let row = state.components.receipts[id], row["task"] == .id(target),
                  row["status"] == .string("ok"), let reviewer = row["approver"]?.uuid,
                  (try? state.requirePairedDevice(reviewer)) != nil,
                  let rule = state.components.rules[record.proposal.source.id],
                  rule["version"] == row["ruleVersion"], rule["enabled"] == .bool(false),
                  state.homeBindingRetained(row, task: target) else { return false }
            return true
        }
        guard run.status == .waiting else { return false }
        if let event, state.homeEventLinks?[task]?.id != event { return false }
        if let receipt, !state.homeReviewRetained(task: task, receipt: receipt, now: now) { return false }
        if run.handoffID == nil {
            for child in related {
                guard state.context.requests[child]?.queuedAfter == task,
                      let index = state.homeRunOffset(child), state.runs[index].status == .queued else { return false }
            }
        }
        return true
    }
}

extension ServerState {
    /// In-flight checks need to detect a pause and resume between snapshots.
    /// These epochs do not change the durable version or historical grants.
    func homeSourceEpochs(_ tasks: [UUID]) -> [ContextScope: UUID] {
        guard let automaticEpochs, !automaticEpochs.isEmpty else { return [:] }
        var result: [ContextScope: UUID] = [:]
        for id in tasks {
            guard let request = context.requests[id] else { continue }
            for scope in request.scope.path {
                if let epoch = automaticEpochs[scope] { result[scope] = epoch }
            }
        }
        return result
    }

    func homeMemoryPaused(_ scope: ResolvedScope) -> Bool {
        guard let disabledMemory, !disabledMemory.isEmpty else { return false }
        return scope.path.contains(where: disabledMemory.contains)
    }

    func homeTaskPaused(_ task: UUID) -> Bool {
        guard disabledMemory?.isEmpty == false, let request = context.requests[task] else { return false }
        if homeMemoryPaused(request.scope) { return true }
        guard request.handoffDigest != nil, let source = handoff(forTargetTask: task)?.sourceTaskID,
              let origin = context.requests[source] else { return false }
        return homeMemoryPaused(origin.scope)
    }

    /// Check original identities, grants and deletion markers, without
    /// resolving any text, steering contents, labels or operation payloads.
    func homeRetainedRun(_ id: UUID, chatIndex: Int? = nil) -> Run? {
        guard let offset = homeRunOffset(id), let request = context.requests[id] else { return nil }
        let run = runs[offset]
        guard let offset = chatIndex ?? app.chats.firstIndex(where: { $0.id == run.chatID }),
              app.chats.indices.contains(offset), app.chats[offset].id == run.chatID else { return nil }
        let chat = app.chats[offset]
        guard homeFactGrant(run, in: chat) != nil,
              let index = chat.messages.firstIndex(where: { $0.id == run.inputMessageID }),
              chat.messages[index].role == .user, chat.messages[index].privateReplyExpiry == nil,
              chat.messages[index].notificationKind == nil, chat.messages[index].attachments?.isEmpty != false
        else { return nil }
        if run.status == .waiting, !homeProjectGrantRetained(request, in: chat) { return nil }
        for item in request.followUps ?? [] where item.display.mode == .steer {
            guard (try? requirePairedDevice(item.deviceID)) != nil else { return nil }
        }
        if run.status == .completed {
            guard chat.messages.indices.contains(index + 1) else { return nil }
            let reply = chat.messages[index + 1]
            guard reply.id == id, reply.role == .assistant, reply.privateReplyExpiry == nil,
                  reply.notificationKind == nil, reply.attachments?.isEmpty != false else { return nil }
        }
        return run
    }

    func homeBindingRetained(_ row: CJ, task: UUID) -> Bool {
        guard let id = row["binding"]?.uuid, let binding = try? activeBinding(id),
              let basis = context.requests[task]?.basis, let settings = components.settings[id],
              basis.epoch(for: binding) == componentEpoch(binding),
              let stamp = try? TaskBasis.fingerprint(binding), basis.bindings[id.uuidString] == stamp,
              let grant = try? agentGrant(binding, settings),
              basis.operationGrants?[id.uuidString] == grant else { return false }
        return true
    }

    func homeReviewRetained(task: UUID, receipt: UUID, now: Date) -> Bool {
        guard let row = components.receipts[receipt], let request = context.requests[task],
              let attempt = request.attemptID, row["attempt"] == .id(attempt), row["task"] == .id(task),
              row["device"] == .id(request.deviceID), row["operationID"] == .id(receipt),
              homeReviewDeadline(row, now: now) != nil, homeBindingRetained(row, task: task),
              let run = homeRetainedRun(task), run.status == .waiting, run.error == "componentApproval"
        else { return false }
        if let id = run.handoffID {
            guard let record = handoffs?.records[id], record.targetTaskID == task,
                  record.status == .awaitingApproval, record.receipt == receipt,
                  homeRetainedRun(record.sourceTaskID) != nil else { return false }
        }
        return true
    }
}
