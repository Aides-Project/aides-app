import AidesCore
import Foundation

/// The original page input lives for at most one approval, and is intentionally
/// absent from the durable receipt and all replayable context rows.
struct ModelTaskApproval: Sendable {
    let payload: CJ
    let device: UUID
    let grant: String
    let binding: UUID
    let destination: String
    let expires: Date

    // Do not keep the payload or a workspace alive in the expiry task.
    static func scheduleExpiry(_ id: UUID, store: StateStore<ServerState>) {
        Task { [weak store] in
            try? await Task.sleep(for:.seconds(300))
            guard let store, await store.snapshot().context.modelApprovals[id] != nil else { return }
            // Authority expires independently of disk availability. A failed
            // best-effort cleanup is retried on the next state revision.
            try? await store.update { state in
                state.context.modelApprovals[id] = nil
            }
        }
    }

    func active(_ id: UUID, in state: ServerState) -> Bool {
        guard Date.now < expires, let input = payload["input"],
              let receipt = state.components.receipts[id], receipt["status"] == .string("waiting"),
              receipt["device"]?.uuid == device, receipt["hostGrant"] == .string(grant),
              let current = try? state.activeBinding(binding), let pageID = payload["binding"]?.uuid,
              let page = try? state.activeBinding(pageID), page.generation == receipt["pageGeneration"]?.uuid,
              current.generation == receipt["generation"]?.uuid, current.version == receipt["version"]?.intValue,
              (try? state.requirePairedDevice(device)) != nil,
              destination == (try? ModelTaskDestination(input,state:state).pin) else { return false }
        return true
    }
}

extension ServerState {
    mutating func retainModelReview(_ pending: inout [String:CJ], id: UUID, binding: ComponentBinding,
                                    device: UUID, grant: String, details: String) throws {
        pruneModelReviews()
        guard context.modelApprovals.count < 16,
              let payload = pending.removeValue(forKey:"payload"), let input = payload["input"] else {
            throw ComponentAdapterError.limit
        }
        let pin = try ModelTaskDestination(input,state:self).pin
        context.modelApprovals[id] = ModelTaskApproval(payload:payload,device:device,grant:grant,binding:binding.id,
                                                      destination:pin,expires:.now.addingTimeInterval(300))
        pending["summary"] = nil
        pending["review"] = nil
        pending["modelTask"] = .string(try TaskBasis.fingerprint(details))
    }

    mutating func pruneModelReviews() {
        for (id,approval) in context.modelApprovals where !approval.active(id,in:self) {
            context.modelApprovals[id] = nil
        }
    }

    func modelApproval(_ id: UUID, device: UUID) -> CJ? {
        guard let approval = context.modelApprovals[id], approval.device == device,
              approval.active(id,in:self) else { return nil }
        return approval.payload
    }

    mutating func cancelModelTask(_ id: UUID, payload: CJ, page: ComponentBinding, device: UUID) throws -> CJ {
        try requirePairedDevice(device)
        let binding = try pageConnector(activeBinding(page.id))
        guard var row = components.receipts[id]?.objectValue, row["modelTask"] != nil,
              row["status"] == .string("dispatching"), row["device"]?.uuid == device,
              row["binding"]?.uuid == binding.id, row["generation"]?.uuid == binding.generation,
              row["page"]?.uuid == page.id, row["pageGeneration"]?.uuid == page.generation,
              row["area"] == payload["area"], row["pageVersion"] == payload["version"]
        else { throw ComponentAdapterError.denied }
        row["status"] = .string("cancelled")
        components.receipts[id] = .object(row)
        return .object(["status":.string("cancelled")])
    }
}

extension ModelHost {
    static func completion(_ receipt: CJ, prior: CJ?) -> CJ {
        guard let prior, prior["modelTask"] != nil, var updated = receipt.objectValue else { return receipt }
        for field in ["modelTask","modelCall","modelReview","modelCallUsage","modelReviewUsage"] {
            updated[field] = prior[field]
        }
        if updated["status"] == .string("unknown"), prior["modelCall"] == nil || prior["modelCallUsage"] != nil {
            updated["status"] = .string("failed")
        }
        return .object(updated)
    }
}
