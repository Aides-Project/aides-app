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
        var lines: [String] = []
        func add(_ role: LocalizedText, _ id: UUID?) {
            if let id { lines.append(L10n.text(role) + " · " + workspace.deviceLabel(id)) }
        }
        add("Initiator", origin)
        add("Executor", executor)
        add("Decision by", approver)
        add("Service decision by", serviceApprover)
        add("Cancelled by", cancelledBy)
        if reviewing { add("Reviewing on", workspace.deviceID) }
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
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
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
