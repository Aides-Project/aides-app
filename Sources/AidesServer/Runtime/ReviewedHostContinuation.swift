import AidesCore
import Foundation

extension ServerState {
    /// Only completed, attributable host receipts can cross an interruption.
    /// Recovery returns the task to waiting. It never opens a shell, restores
    /// a cursor, reuses a decision or reconstructs private content.
    func canContinueReviewedHostActions(_ task: UUID) -> Bool {
        guard let pin = context.requests[task], pin.taskID == task,
              pin.basis?.defaultTools == true, pin.needsNewApproval != true,
              let attempt = pin.hostActionAttempt, pin.attemptID == attempt,
              let offer = pin.ordinaryHostOffer, offer == agentToolOffer(for: pin.deviceID),
              let run = runs.first(where: { $0.id == task }), let record = run.hostReview,
              record.attempt == attempt, record.status == .returned || record.status == .failed,
              run.status == .running || run.status == .waiting || run.status == .queued,
              let model = replyProfile(for: run), app.canUse(model, interactively: true),
              (try? validateRequest(run, model: model)) != nil else { return false }
        let history = (run.hostActionHistory ?? []) + [record]
        var sessions = Set<String>()
        var calls = Set<UUID>()
        var receipts = Set<UUID>()
        for action in history where action.attempt == attempt {
            guard action.status == .returned || action.status == .failed,
                  calls.insert(action.call).inserted, receipts.insert(action.id).inserted,
                  action.resultDigest != nil,
                  action.decision == true, let reviewer = action.reviewer,
                  (try? requirePairedDevice(reviewer)) != nil,
                  tokenOwners.contains(where: { $0.value == reviewer && action.seal($0.key) == action.credentialSeal }),
                  action.executor == offer.host, action.requester == pin.deviceID,
                  action.sequence == pin.steering.sequence,
                  let call = context.calls[action.call], call.taskID == task,
                  call.attemptID == attempt, call.purpose == .reply, call.modelID == pin.modelID,
                  call.dispatchedAt != nil, call.receivedAt != nil else { return false }
            // Terminal output itself is ephemeral. An approved write or a
            // subsequent observed read can close a previously live session.
            if action.status == .returned {
                switch action.action {
                case .search, .open:
                    guard action.session == nil, action.running == nil else { return false }
                case .start, .startIn, .write, .resize, .stop:
                    guard let alias = action.session, let live = action.running else { return false }
                    if action.action == .start || action.action == .startIn {
                        guard sessions.insert(alias).inserted else { return false }
                    }
                    guard sessions.contains(alias) else { return false }
                    if !live {
                        guard action.exitCode != nil else { return false }
                        sessions.remove(alias)
                    }
                default: return false
                }
            } else if action.running == true {
                return false
            }
        }
        guard sessions.isEmpty else { return false }
        let rows = agentReceipts(task)
        guard !rows.contains(where: { ["unknown", "dispatching"].contains($0.1["status"]?.text) }) else { return false }
        let pending = rows.filter { $0.1["status"] == .string("waiting") }
        if pending.isEmpty {
            // Continued lookup is independent of component mutation. A
            // pending/unknown write still needs its own reconciliation.
            return run.error != "componentApproval" && run.error != "componentUnknown" &&
                rows.allSatisfy { $0.1["status"] == .string("excerpt") || $0.1["payload"]?["readOnly"] == .bool(true) }
        }
        guard run.status == .queued || (run.status == .waiting && run.error == "componentApproval"),
              pending.count == 1, let (id, row) = pending.first,
              row["device"]?.uuid == pin.deviceID, row["attempt"]?.uuid == attempt,
              row["approved"] == (run.status == .queued ? .bool(true) : nil),
              let payload = row["payload"], payload["proposalAttempt"]?.uuid == attempt,
              let bindingID = row["binding"]?.uuid, let binding = try? activeBinding(bindingID),
              let descriptor = try? Policy().agentAction(pin, binding: binding, payload: payload, id: id, in: self),
              descriptor["execution"]?["adapter"] == .string("storage"),
              payload["readOnly"] == .bool(false) else { return false }
        return true
    }
}

extension ClaimedReply {
    /// Only a new proposal can be reviewed. In particular, a provider retry
    /// cannot repeat the same terminal launch to reconstruct lost stdout.
    func repeatsPriorLaunch(_ action: AgentHostAction) throws -> Bool {
        guard action.kind == .start || action.kind == .startIn, let latest = run.hostReview else { return false }
        let key = try action.fingerprint()
        return ((run.hostActionHistory ?? []) + [latest]).contains {
            $0.attempt != owner.attemptID && $0.status == .returned && $0.arguments == key
        }
    }
}
