import AidesCore
import Foundation

extension ServerState {
    /// Pairing removal is a single transaction. Never reschedule a dispatched
    /// effect whose delivery may already be in progress.
    mutating func revokePendingDecisions(by device: UUID) {
        for (key, permit) in context.serviceLinks where permit.origin == device || permit.approver == device {
            context.serviceLinks[key] = nil
        }
        for key in context.comparisonExports.keys where components.receipts[key]?["device"]?.uuid == device ||
            components.receipts[key]?["approver"]?.uuid == device {
            context.comparisonExports[key] = nil
        }
        for (key, item) in context.pageResults where item.device == device ||
            components.receipts[key]?["approver"]?.uuid == device || components.receipts[key]?["executionDevice"]?.uuid == device {
            context.pageResults[key] = nil
        }
        for (key, receipt) in components.receipts {
            guard let status = receipt["status"]?.text, ["waiting", "dispatching"].contains(status),
                  receipt["device"]?.uuid == device || receipt["approver"]?.uuid == device ||
                  receipt["serviceApprovers"]?.list.contains(.id(device)) == true ||
                  receipt["executionDevice"]?.uuid == device,
                  var fields = receipt.objectValue else { continue }
            fields["status"] = .string(status == "waiting" ? "denied" : "unknown")
            for field in ["payload", "review", "summary", "approved", "evidence"] { fields[field] = nil }
            components.receipts[key] = .object(fields)
            context.modelApprovals[key] = nil
            if let task = receipt["task"]?.uuid, receipt["source"] == .string("agent"),
               receipt["device"]?.uuid != device,
               let index = runs.firstIndex(where: { $0.id == task && !$0.status.isTerminal }) {
                transitionRun(at: index, to: .cancelled)
                runs[index].updatedAt = .now
                runs[index].approvedCloud = false
                discardChatAttachments(for: task)
                context.replyRevision = app.revision + 1
            }
        }
    }
}
