import AidesCore
import SwiftUI

/// A one-shot request to reveal the original review UI. Decisions still use
/// the same task or activity controls and their existing authorization checks.
@MainActor @Observable
final class HomeAgentReview {
    private var pending: HomeAgentReading.Reference?

    func request(_ item: HomeAgentItem) { pending = .init(item) }
    func clear() { pending = nil }

    func target(in workspace: Workspace) -> HomeAgentItem? {
        guard let pending, ChatSession(workspace) != nil else { return nil }
        return workspace.home.snapshot?.items.first {
            pending.matches($0) && $0.receiptID != nil && ($0.expiresAt ?? .distantFuture) > .now
        }
    }
}

extension EnvironmentValues {
    @Entry var homeReview: HomeAgentReview? = nil
}

extension ComponentReceipts {
    func homeReviewable(_ review: HomeAgentReview?) -> ComponentReceiptInbox.Item? {
        guard let target = review?.target(in: workspace), target.taskID == nil, let page = target.pageID,
              let inbox, inbox.isCurrent, inbox.project == target.projectID, !inbox.busy, inbox.reviewing == nil else {
            return nil
        }
        return inbox.items.first {
            $0.id == target.receiptID && $0.status == .waiting && $0.binding.fieldID == page.uuidString
        }
    }
}
