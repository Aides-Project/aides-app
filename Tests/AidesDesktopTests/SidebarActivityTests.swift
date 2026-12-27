import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct SidebarActivityTests {
    private func receipt(_ status: ComponentReceiptInbox.Item.Status, running: Bool = false) -> ComponentReceiptInbox.Item {
        .init(id: UUID(), status: status, operation: "post", summary: "Review", detail: nil,
              binding: .null, source: "Test", timestamp: nil, expires: nil, devices: .init(.null),
              needsReview: false, modelRunning: running)
    }

    @Test func pendingCountsDecisionsAndUnconfirmedResultsOnly() {
        let model = receipt(.unknown, running: true)
        let active = SidebarActivity(receipts: [model], runs: [])
        #expect(active.pending == 0 && active.inProgress)
        let mixed = SidebarActivity(receipts: [model, receipt(.waiting), receipt(.unknown)], runs: [])
        #expect(mixed.pending == 2 && mixed.inProgress)
        let empty = SidebarActivity(receipts: [], runs: [])
        #expect(empty.pending == 0 && !empty.inProgress)
    }

    @Test func deliveryUnknownTakesPriorityOverRunningState() {
        let chat = Chat(title: "Changes", role: .task)
        var task = RunSummary(title: "Changes", chatID: chat.id)
        task.status = .running
        let active = SidebarActivity(receipts: [], runs: [.init(summary: task, chat: chat, unknown: false)])
        #expect(active.pending == 0 && active.inProgress)
        let uncertain = SidebarActivity(receipts: [], runs: [.init(summary: task, chat: chat, unknown: true)])
        #expect(uncertain.pending == 1 && !uncertain.inProgress)
        task.status = .waiting
        let review = SidebarActivity(receipts: [receipt(.waiting)], runs: [.init(summary: task, chat: chat, unknown: false)])
        #expect(review.pending == 2 && !review.inProgress)
    }
}
