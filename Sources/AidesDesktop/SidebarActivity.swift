import Foundation

extension ComponentReceiptInbox.Item {
    /// Hosts also use "unknown" for model requests that are still running.
    /// Those can be cancelled, but require no decision or verification yet.
    var needsAttention: Bool { status == .waiting || !modelRunning }
}

struct SidebarActivity {
    let pending: Int
    let inProgress: Bool

    init(receipts: [ComponentReceiptInbox.Item], runs: [AreaRunFeed.Row]) {
        pending = receipts.count(where: \.needsAttention) + runs.count(where: \.needsAttention)
        inProgress = receipts.contains(where: \.modelRunning) || runs.contains {
            !$0.needsAttention && $0.summary.isPendingReply
        }
    }
}
