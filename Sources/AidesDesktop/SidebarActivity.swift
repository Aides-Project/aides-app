import Foundation

extension ComponentReceiptInbox.Item {
    /// Hosts also use "unknown" for model requests that are still running.
    /// Those can be cancelled, but require no decision or verification yet.
    var needsAttention: Bool { status == .waiting || !modelRunning }
}

extension AreaRunFeed.Row {
    func needsAttention(servicePending: Set<UUID>) -> Bool {
        needsAttention || (summary.status == .running && summary.hasOperations == true && servicePending.contains(id))
    }
}

struct SidebarActivity {
    let pending: Int
    let inProgress: Bool

    init(receipts: [ComponentReceiptInbox.Item], runs: [AreaRunFeed.Row], servicePending: Set<UUID> = []) {
        pending = receipts.count(where: \.needsAttention) + runs.count { $0.needsAttention(servicePending: servicePending) }
        inProgress = receipts.contains(where: \.modelRunning) || runs.contains {
            !$0.needsAttention(servicePending: servicePending) && $0.summary.isPendingReply
        }
    }
}
