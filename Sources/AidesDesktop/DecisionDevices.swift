import AidesCore
import SwiftUI

/// Only the workspace can attribute an action. Do not infer the executor or
/// approver from whoever is currently looking at a receipt.
struct DecisionDevices: Equatable {
    let origin: UUID?
    let executor: UUID?
    let approver: UUID?
    let serviceApprover: UUID?
    let cancelledBy: UUID?

    init(origin: UUID?, executor: UUID?, approver: UUID? = nil, serviceApprover: UUID? = nil,
         cancelledBy: UUID? = nil) {
        self.origin = origin
        self.executor = executor
        self.approver = approver
        self.serviceApprover = serviceApprover
        self.cancelledBy = cancelledBy
    }

    init(_ row: ComponentJSON) {
        self.init(origin: UUID(uuidString: row.text("originDevice")), executor: UUID(uuidString: row.text("executionDevice")),
                  approver: UUID(uuidString: row.text("approver")), serviceApprover: UUID(uuidString: row.text("serviceApprover")),
                  cancelledBy: UUID(uuidString: row.text("cancelledBy")))
    }

    @MainActor func labels(in workspace: Workspace, reviewing: Bool = false) -> [String] {
        // Preserve legacy receipts with no role data. A missing executor must
        // never be inferred from the host or from the Mac reading the receipt.
        guard reviewing || origin != nil || executor != nil || approver != nil ||
                serviceApprover != nil || cancelledBy != nil else { return [] }
        func role(_ title: LocalizedText, _ id: UUID?) -> String {
            L10n.text(title) + " · " + workspace.deviceLabel(id, includeHost: false)
        }
        var lines = [role("Initiator", origin), workspace.workspaceHostLabel, role("Executor", executor)]
        if let approver { lines.append(role("Decision by", approver)) }
        if let serviceApprover { lines.append(role("Service decision by", serviceApprover)) }
        if let cancelledBy { lines.append(role("Cancelled by", cancelledBy)) }
        if reviewing { lines.append(role("Reviewing on", workspace.deviceID)) }
        return lines
    }

    @MainActor static func localReview(in workspace: Workspace) -> [String] {
        DecisionDevices(origin: workspace.deviceID, executor: workspace.files.board.host)
            .labels(in: workspace, reviewing: true)
    }
}

struct DecisionLabels: View {
    let lines: [String]

    var body: some View {
        if !lines.isEmpty {
            Text(verbatim: lines.joined(separator: "\n"))
                .desktopUIFont(.callout)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(ReviewSecondary())
                .accessibilityElement(children: .combine)
        }
    }
}

extension OperationDetails {
    var devices: DecisionDevices {
        DecisionDevices(origin: originDevice, executor: executionDevice, approver: approver,
                        serviceApprover: serviceApprover)
    }

    var displayStatus: String? {
        switch decisionStatus {
        case "waiting", "pending": L10n.text("Pending approval")
        case "approved": L10n.text("Approved")
        case "dispatching", "dispatched", "running": L10n.text("In progress")
        case "unknown": L10n.text("Result unknown")
        case "ok", "verified", "completed": L10n.text("Completed")
        case "failed": L10n.text("Failed")
        case "cancelled": L10n.text("Cancelled")
        case "denied": L10n.text("Denied")
        default: nil
        }
    }
}
