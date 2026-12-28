import AidesCore
import SwiftUI

@MainActor @Observable
final class HomeTaskDraft {
    let id = UUID()
    let target: ChatFollowUpTarget
    var text = "" {
        didSet { if !text.utf8.elementsEqual(oldValue.utf8) { pending = nil } }
    }
    var pending: UUID?
    private(set) var recovered = false

    func recover(_ receipt: ChatFollowUpDelivery) {
        guard pending == receipt.id, target == receipt.target else { return }
        text = ""
        recovered = true
    }

    init(_ target: ChatFollowUpTarget) { self.target = target }
    var binding: Binding<String> { Binding(get: { self.text }, set: { self.text = $0 }) }
}

/// A one-shot request to reveal the original review UI. Decisions still use
/// the same task or activity controls and their existing authorization checks.
@MainActor @Observable
final class HomeAgentReview {
    private var pending: HomeAgentReading.Reference?

    private var queued: HomeAgentReading.Reference?

    func request(_ item: HomeAgentItem) { clear(); pending = .init(item) }
    func requestQueue(_ item: HomeAgentItem) { clear(); queued = .init(item) }
    func clear() { pending = nil; queued = nil }

    func queueTarget(in workspace: Workspace, chat: UUID) -> UUID? {
        guard let queued, !workspace.home.isRechecking, ChatSession(workspace) != nil,
              let item = workspace.home.snapshot?.items.first(where: queued.matches),
              item.chatID == chat, (item.expiresAt ?? .distantFuture) > .now else { return nil }
        return item.queuedSource(in: workspace.state)
    }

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
              let area = target.areaID, let inbox, inbox.isCurrent, inbox.area == area,
              inbox.project == target.projectID, !inbox.busy, inbox.reviewing == nil else {
            return nil
        }
        return inbox.items.first {
            $0.id == target.receiptID && $0.status == .waiting && $0.binding.fieldID == page.uuidString
        }
    }
}

extension HomeAgentReading {
    /// The answer, the requesting conversation, and the exact citation must
    /// still belong together when the host returns from its source check.
    func openTask(_ task: HomeAgentTaskReference, conversation id: UUID, turn index: Int,
                  in snapshot: HomeAgentSnapshot) -> HomeAgentAction? {
        guard !history, !managing, snapshot.settings.enabled,
              let thread = conversation(in: snapshot), thread.id == id,
              thread.turns.indices.contains(index), thread.turns[index].tasks?.contains(task) == true else { return nil }
        var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .openTask)
        request.conversationID = id
        request.task = task
        return request
    }
}

extension HomeAgentTaskReference {
    func link(in state: AppState) -> HandoffNotice.Destination? {
        let target = HandoffNotice.Destination(chat: chatID, message: messageID)
        guard let run = state.tasks.first(where: { $0.id == taskID }),
              run.chatID == chatID, run.inputMessageID == messageID,
              ChatMessageNavigation.resolve(target, in: state) != nil else { return nil }
        return target
    }
}

extension HomeAgentItem {
    @MainActor func queuedSource(in state: AppState) -> UUID? {
        guard let message = queuedMessageID, let parent = sourceTask(in: state),
              let chatID = parent.chatID, parent.status == .waiting, message != parent.inputMessageID,
              let chat = state.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }),
              chat.messages.contains(where: { $0.id == message && $0.role == .user }),
              ChatFollowUpReceipts.pending(in: state, chatID: chatID).contains(where: {
                  $0.id == message && $0.taskID == parent.id && $0.originMessageID == parent.inputMessageID
              }) else { return nil }
        return message
    }

    func sourceTask(in state: AppState) -> RunSummary? {
        guard let chatID, let taskID, WorkspaceLocation.searchDestination(chat: chatID, in: state) != nil,
              let run = state.tasks.first(where: { $0.id == taskID }), run.chatID == chatID,
              run.status == (kind == .dependency ? .completed : .waiting) else { return nil }
        return run
    }
}

extension WorkspaceNavigation {
    /// Claim only after the window is available and the fresh device
    /// projection still contains the exact version selected by the host.
    @MainActor mutating func openHomeNotice(_ item: HomeAgentItem, home: HomeAgentClient, workspace: UUID?,
                                           reader: HomeAgentReading, ready: Bool) -> Bool {
        guard ready, !home.isRechecking, let current = home.snapshot,
              current.workspaceID == workspace, current.items.contains(item),
              (item.expiresAt ?? .distantFuture) > .now, home.consumeSelection(item) else { return false }
        openHome()
        reader.reply(to: item, in: current)
        reader.expanded = .init(item)
        return true
    }
}

extension HomeAgentConversation.Turn {
    func citedItems(in snapshot: HomeAgentSnapshot) -> [HomeAgentItem] {
        var seen = Set<String>()
        return (itemVersions ?? []).compactMap { version in
            guard !version.isEmpty, seen.insert(version).inserted else { return nil }
            let matches = snapshot.items.filter { $0.version == version && ($0.expiresAt ?? .distantFuture) > .now }
            guard matches.count == 1, let current = matches.first else { return nil }
            if let id = current.taskID, updatedTaskIDs?.contains(id) == true { return nil }
            return current
        }
    }
}
