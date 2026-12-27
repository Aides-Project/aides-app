import AidesCore
import Foundation

extension ServerState {
    /// The exact file pin is intentionally memory-only. Losing the preview
    /// cannot authorize a new enumeration or a replacement after restart.
    var interruptedFileHandoffs: Set<UUID> {
        guard let records = handoffs?.records else { return [] }
        return Set(runs.compactMap { run in
            guard !run.status.isTerminal, let id = run.handoffID, let record = records[id],
                  record.targetTaskID == run.id, case .rename = record.proposal.action,
                  record.status == .awaitingApproval, context.fileHandoffPreviews[run.id] == nil,
                  !unresolvedHandoff(record) else { return nil }
            return run.id
        })
    }

    /// The ledger references an operation, never a model answer. Require the
    /// matching durable row as well as the executor's verified commit. A mail
    /// read, for example, can succeed without the requested write succeeding.
    private func committedHandoff(_ record: AreaHandoffRecord, run: Run) -> Bool {
        guard record.status == .completed, run.status == .completed, let key = record.receipt,
              let row = components.receipts[key], row["source"] == .string("agent"),
              row["task"]?.uuid == run.id, row["device"]?.uuid == record.deviceID,
              row["binding"]?.uuid == record.proposal.source.binding, row["status"] == .string("ok")
        else { return false }
        switch record.proposal.action {
        case .shiftEvent, .addTravelEvent: return row["operation"] == .string("commit")
        case .pauseRule: return row["operation"] == .string("pauseRule") && row["enabled"] == .bool(false)
        case .rename:
            guard let digest = run.handoffDigest,
                  let id = try? OperationGateway.operationID(TaskBasis.fingerprint(["rename", digest])) else { return false }
            return key == id && row["operation"]?.stringValue != nil
        case .markRead:
            // The durable mail rows intentionally omit the operation and all
            // inputs. The lookup has a known, non-private ID, unlike the write.
            guard row["mail"] == .bool(true), let binding = record.proposal.source.binding,
                  let id = try? MailHandoff.lookupID(task: run.id, binding: binding), key != id,
                  let find = components.receipts[id] else { return false }
            return find["source"] == .string("agent") && find["mail"] == .bool(true) &&
                find["task"]?.uuid == run.id && find["device"]?.uuid == record.deviceID &&
                find["binding"]?.uuid == binding && find["status"] == .string("ok")
        }
    }

    /// Once a call has crossed the dispatch fence, neither cancellation nor a
    /// missing final model reply can prove that the change did not happen.
    func unresolvedHandoff(_ record: AreaHandoffRecord) -> Bool {
        if record.status == .unknown { return true }
        if let key = record.receipt, let row = components.receipts[key] {
            if ["unknown", "dispatching"].contains(row["status"]?.text) { return true }
            if row["status"] == .string("ok"), record.status.mayExecute,
               row["operation"] != .string("find") { return true }
        }
        return components.receipts.values.contains { row in
            row["task"]?.uuid == record.targetTaskID && row["source"] == .string("agent") &&
                ["unknown", "dispatching"].contains(row["status"]?.text)
        }
    }

    /// An explicit rejection is different from the task being cancelled.
    /// Capture this before finishAgentReceipts strips the approval bit.
    mutating func cancelHandoff(_ run: Run) {
        guard let id = run.handoffID, let record = handoffs?.records[id],
              record.targetTaskID == run.id, record.status.mayExecute else { return }
        let rejected = record.receipt.flatMap { components.receipts[$0] }.map {
            $0["task"]?.uuid == run.id && $0["status"] == .string("waiting") &&
                $0["approved"] == .bool(false) && $0["approver"]?.uuid != nil && $0["decisionTime"] != nil
        } ?? false
        let status: AreaHandoffStatus = unresolvedHandoff(record) ? .unknown : (rejected ? .declined : .cancelled)
        handoffs?.records[id]?.status = status
        handoffs?.records[id]?.updatedAt = .now
    }

    /// Unknown dispatch, expired private previews and approvals are not
    /// ordinary reply interruptions. The versioned retry endpoint must also
    /// reject a legacy client attempting to resume them by task ID.
    func mayResumeHandoff(_ record: AreaHandoffRecord, run: Run) -> Bool {
        guard record.status.mayExecute, run.status == .waiting, run.id == record.targetTaskID,
              run.handoffID == record.id, run.handoffDigest == (try? record.digest()),
              run.error != "componentApproval", run.error != "componentUnknown",
              !unresolvedHandoff(record), (try? validateHandoffEndpoints(record)) != nil else { return false }
        let rows = agentReceipts(run.id)
        if rows.isEmpty { return record.receipt == nil && run.hadComponentReview != true }
        // An approved but not yet dispatched operation may be continued only
        // under the original approval. Never reconstruct transient data.
        guard rows.count == 1, let (id, row) = rows.first, id == record.receipt,
              row["status"] == .string("waiting"), row["approved"] == .bool(true),
              let approver = row["approver"]?.uuid, (try? requirePairedDevice(approver)) != nil,
              let time = row["timestamp"]?.intValue, Date().timeIntervalSince1970 < Double(time) + 300 else { return false }
        switch record.proposal.action {
        case .rename: return context.fileHandoffPreviews[run.id] != nil
        case .markRead: return context.mail[run.id]?.active(run.id, in: self) == true
        case .shiftEvent, .addTravelEvent, .pauseRule: return true
        }
    }

    private func handoffStatus(_ record: AreaHandoffRecord, run: Run?) -> HandoffNotice.Status {
        guard let run else {
            switch record.status {
            case .needsModel: return .needsModel
            case .needsAuthorization: return .needsAuthorization
            default: return .unknown
            }
        }
        guard run.handoffID == record.id, run.handoffDigest == (try? record.digest()),
              run.inputMessageID == record.targetMessageID, run.chatID == record.targetChatID
        else { return .unknown }
        if record.status == .completed { return committedHandoff(record, run: run) ? .completed : .unknown }
        if record.status == .unknown || run.error == "componentUnknown" { return .unknown }
        if run.status != .running && unresolvedHandoff(record) { return .unknown }
        if record.status == .declined { return .declined }
        switch run.status {
        case .queued: return record.status == .delivered ? .delivered : .processing
        case .running: return .processing
        case .waiting:
            if run.error == "componentApproval" { return .awaitingApproval }
            return mayResumeHandoff(record, run: run) ? .interrupted : .failed
        case .failed: return .failed
        case .cancelled: return .cancelled
        default: return .unknown
        }
    }

    private func permitsHandoffLink(_ record: AreaHandoffRecord, status: HandoffNotice.Status) -> Bool {
        do {
            let source = record.proposal.source
            if status == .completed {
                // Success changes the version used to select the original.
                // Recheck live ownership and grants, not the pre-write version.
                try validateHandoffChats(record)
                try WorkspaceSourceAuth(self).verify(source)
                try validateWorkspaceOwner(source)
                if source.kind == .external || source.kind == .file { try validateWorkspaceSource(source) }
            } else {
                try validateHandoffEndpoints(record)
            }
            if let id = source.binding {
                let binding = try activeBinding(id)
                guard binding.area == record.targetAreaID, binding.generation == source.generation,
                      binding.projects.isEmpty || record.proposal.projectID.map(binding.projects.contains) == true,
                      connectionEnabled(for: id) else { return false }
                if let pin = context.requests[record.targetTaskID] {
                    guard let basis = pin.basis, let package = installed?[binding.component],
                          basis.epoch(for: binding) == componentEpoch(binding),
                          basis.allows(binding, package: package) else { return false }
                }
            }
            return true
        } catch { return false }
    }

    /// Reuse the exact receipt and link checks used by the original chats.
    /// The caller has already selected one recent record by its host-issued ID.
    func verifiedPauseHandoff(_ record: AreaHandoffRecord, run: Run) -> Bool {
        record.proposal.action == .pauseRule && run.id == record.targetTaskID &&
            handoffStatus(record, run: run) == .completed && permitsHandoffLink(record, status: .completed)
    }

    struct HandoffDisplay {
        let chatID: UUID
        let notice: HandoffNotice
    }

    /// Build once per snapshot, never per ordinary chat message. Deltas can
    /// resolve just their referenced messages. A revoked principal gets no
    /// action, paired chat identifier, source text, pending handle or link.
    func handoffDisplays(for device: UUID?, matching ids: Set<UUID>? = nil) -> [UUID: HandoffDisplay] {
        guard ids?.isEmpty != true, let records = handoffs?.records, !records.isEmpty, let device,
              (try? requirePairedDevice(device)) != nil else { return [:] }
        var result: [UUID: HandoffDisplay] = [:]
        for (id, record) in records where record.workspaceID == workspaceID && id == record.id {
            if let ids, !ids.contains(record.targetMessageID), !ids.contains(record.sourceTaskID) { continue }
            let run = runs.first { $0.id == record.targetTaskID }
            let status = handoffStatus(record, run: run)
            let allowed = permitsHandoffLink(record, status: status)
            let action: HandoffNotice.Action? = switch record.proposal.action {
            case .shiftEvent: .shiftEvent
            case .addTravelEvent: nil
            case .rename: .rename
            case .markRead: .markRead
            case .pauseRule: .pauseRule
            }
            let pending = allowed && run == nil && record.status.needsInput
            let incoming = HandoffNotice(status: status, incoming: true,
                destination: allowed ? .init(chat: record.sourceChatID, message: record.sourceMessageID) : nil,
                action: allowed ? action : nil, pending: pending ? record.id : nil,
                requiresLocal: pending && record.proposal.source.localOnly)
            let outgoing = HandoffNotice(status: status, incoming: false,
                destination: allowed ? .init(chat: record.targetChatID, message: record.targetMessageID) : nil)
            result[record.targetMessageID] = .init(chatID: record.targetChatID, notice: incoming)
            result[record.sourceTaskID] = .init(chatID: record.sourceChatID, notice: outgoing)
        }
        return result
    }
}

extension ServerState.HandoffDisplay {
    static func text(_ detail: String, chinese: Bool) -> String {
        (chinese ? "Aides 转交" : "Aides handoff") + "\n" + detail
    }

    /// Older clients render just the ordinary text field. Keep its original
    /// language, and avoid leaving "Awaiting action" after a terminal receipt.
    /// This projection is never copied back to the durable transcript.
    func fallback(for message: Message) -> Message {
        let chinese = message.text.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) }
        let status: String = switch notice.status {
        case .delivered: chinese ? "已送达" : "Delivered"
        case .needsModel: chinese ? "待选择模型" : "Waiting for a model"
        case .needsAuthorization: chinese ? "待补充授权" : "Waiting for authorization"
        case .awaitingApproval: chinese ? "待审批" : "Waiting for approval"
        case .processing: chinese ? "处理中" : "Processing"
        case .interrupted: chinese ? "已中断" : "Interrupted"
        case .completed: chinese ? "已完成修改" : "Change completed"
        case .declined: chinese ? "已拒绝" : "Declined"
        case .cancelled: chinese ? "已取消" : "Cancelled"
        case .failed: chinese ? "处理失败" : "Failed"
        case .unknown: chinese ? "结果未知，请先核对原件" : "Outcome unknown. Check the original first."
        }
        return Message(Self.text(status, chinese: chinese),
                       role: message.role, now: message.createdAt, id: message.id)
    }
}
