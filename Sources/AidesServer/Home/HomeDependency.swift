import AidesCore
import Foundation

private extension AreaHandoffRecord {
    /// An optional follow-up is useful briefly. Older receipts stay in the
    /// original conversations without being suggested again on startup.
    var homeFollowUpEnd: Date {
        // Workspace JSON persists whole seconds. Keep the same deadline after restart.
        Date(timeIntervalSince1970: updatedAt.timeIntervalSince1970.rounded(.down) + 86_400)
    }
}

extension ServerState {
    /// Only the first pass scans the handoff ledger. Subsequent completions
    /// insert their IDs in the same transaction as the operation outcome.
    mutating func maintainHomeDependencies(now: Date) {
        let records = handoffs?.records ?? [:]
        let ids = context.homeDependencyIDs ?? Set(records.keys)
        guard !ids.isEmpty else {
            if context.homeDependencyIDs == nil { context.homeDependencyIDs = [] }
            return
        }
        let recent = ids.filter { id in
            guard let record = records[id] else { return false }
            return record.id == id && record.workspaceID == workspaceID && record.status == .completed &&
                record.proposal.action == .pauseRule && record.homeFollowUpEnd > now
        }
        if recent != context.homeDependencyIDs { context.homeDependencyIDs = recent }
    }

    func homeDependencyFacts(for device: UUID, now: Date) -> [HomeCandidate] {
        guard let records = handoffs?.records, !records.isEmpty,
              (try? requirePairedDevice(device)) != nil else { return [] }
        let ids = context.homeDependencyIDs ?? Set(records.keys)
        return ids.compactMap { id in
            guard let record = records[id], record.id == id, record.workspaceID == workspaceID,
                  record.status == .completed, record.proposal.action == .pauseRule,
                  !homeTaskPaused(record.sourceTaskID), !homeTaskPaused(record.targetTaskID),
                  record.createdAt <= record.updatedAt, record.updatedAt <= now, record.homeFollowUpEnd > now,
                  !record.proposal.source.localOnly || record.deviceID == device else { return nil }
            return homePauseResult(record, now: now)
        }
    }

    /// Never infer a relationship from similar titles, or from either assistant
    /// message. Only the originating chat can be opened by this suggestion.
    private func homePauseResult(_ record: AreaHandoffRecord, now: Date) -> HomeCandidate? {
        let source = record.proposal.source
        guard source.kind == .rule, source.version > 0, source.version < Int.max,
              let receipt = record.receipt, let row = components.receipts[receipt],
              row["operationID"]?.uuid == receipt, row["area"]?.uuid == record.targetAreaID,
              let reviewer = row["approver"]?.uuid, (try? requirePairedDevice(reviewer)) != nil,
              let raw = components.rules[source.id],
              let rule = HomeRuleSource(source.id, raw: raw, in: self, now: now),
              rule.binding.id == source.binding, rule.binding.generation == source.generation,
              let settings = components.settings[rule.binding.id],
              let grant = try? agentGrant(rule.binding, settings),
              context.requests[record.targetTaskID]?.basis?.operationGrants?[rule.binding.id.uuidString] == grant,
              rule.version == source.version + 1, row["ruleVersion"] == .int(rule.version),
              raw["editedBy"] == .id(reviewer), raw["enabled"] == .bool(false),
              raw["status"] == .string("paused"), raw["current"] == nil, raw["pending"] == .array([]),
              row["executionDevice"]?.uuid == devices?.host, let name = rule.name else { return nil }

        // An already continued source chat needs no additional prompt. The
        // target may have received newer, unrelated requests in its inbox.
        guard let chat = app.chats.first(where: { $0.id == record.sourceChatID && $0.archivedAt == nil }),
              chat.messages.last?.id == record.sourceTaskID, chat.messages.last?.role == .assistant,
              let origin = homeDependencyRun(record.sourceTaskID), origin.status == .completed,
              homeFactScope(origin, in: chat) != nil,
              let destination = app.chats.first(where: { $0.id == record.targetChatID && $0.archivedAt == nil }),
              let task = homeDependencyRun(record.targetTaskID),
              context.requests[task.id]?.deviceID == record.deviceID, homeFactScope(task, in: destination) != nil,
              verifiedPauseHandoff(record, run: task), let digest = task.handoffDigest else { return nil }

        var end = record.homeFollowUpEnd
        if let seconds = settings["expires"]?.intValue {
            end = min(end, Date(timeIntervalSince1970: Double(seconds)))
        }
        if let connection = settings["connection"]?.uuid {
            guard accountState(connection) == .active else { return nil }
            if let seconds = components.connections[connection]?["expiresAt"]?.intValue {
                end = min(end, Date(timeIntervalSince1970: Double(seconds)))
            }
        }
        guard now < end, let version = try? TaskBasis.fingerprint([digest, receipt.uuidString, rule.pin]) else {
            return nil
        }
        let evidence = [
            "The original chat requested a pause and was waiting for the owning Area to confirm it.",
            "The linked task now has an approved operation receipt. The same automation is still paused at the recorded version.",
            "No later turn exists in the original chat. The user can return there to review the result and continue their plan."
        ]
        return HomeCandidate(id: "handoff/\(record.id)", version: version, kind: .dependency,
                             chatID: chat.id, taskID: origin.id, areaID: record.sourceAreaID, projectID: chat.projectID,
                             expiresAt: end, evidence: evidence, sourceNames: [name], relatedTasks: [record.targetTaskID])
    }

    private func homeDependencyRun(_ id: UUID) -> Run? {
        if let index = context.homeRunOffsets[id], runs.indices.contains(index), runs[index].id == id {
            return runs[index]
        }
        // A freshly decoded snapshot may not have rebuilt the ephemeral index yet.
        return runs.last { $0.id == id }
    }

    /// Match both ends of each queue receipt. Never count other sends in the
    /// same chat, or project the queued text onto the parent's approval card.
    func homeBlockedQueueCount(_ run: Run, for device: UUID) -> Int {
        homeBlockedQueue(run, for: device).count
    }

    func homeBlockedQueue(_ run: Run, for device: UUID) -> [RunFollowUp] {
        guard run.status == .waiting, let additions = context.requests[run.id]?.followUps, !additions.isEmpty,
              (try? requirePairedDevice(device)) != nil,
              let head = homeDependencyRun(run.id), head.status == .waiting, head.chatID == run.chatID,
              let chat = app.chats.first(where: { $0.id == head.chatID && $0.archivedAt == nil }),
              head.handoffID == nil, homeFactScope(head, in: chat) != nil else { return [] }
        var linked = Set<UUID>()
        var result = [RunFollowUp]()
        for addition in additions {
            let receipt = addition.display
            guard receipt.mode == .queue, receipt.status == .queued, receipt.chatID == chat.id,
                  receipt.taskID == head.id, receipt.originMessageID == head.inputMessageID,
                  let id = receipt.queuedTaskID, let pin = context.requests[id],
                  pin.queuedAfter == head.id, pin.queueHistoryRevision == nil, pin.deviceID == addition.deviceID,
                  let child = homeDependencyRun(id), child.status == .queued, child.inputMessageID == receipt.id,
                  child.submissionID == addition.requestID, child.submissionDigest == addition.digest,
                  child.handoffID == nil, homeFactScope(child, in: chat) != nil else { continue }
            if linked.insert(id).inserted { result.append(addition) }
        }
        return result
    }
}
