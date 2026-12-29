import AidesCore
import SwiftUI

/// Window-local state. A destination carries identifiers only. Reconstruct
/// every visible name, answer and target from the current authorized snapshot.
@MainActor @Observable
final class HomeAgentReading {
    struct Reference: Hashable {
        let id: String
        let version: String

        init(_ item: HomeAgentItem) { id = item.id; version = item.version }
        func matches(_ item: HomeAgentItem) -> Bool { item.id == id && item.version == version }
    }

    struct Target: Hashable {
        var source: Reference?
        var conversation: UUID?
    }

    let window = UUID()
    let research = HomeResearchDraft()
    var target = Target()
    var expanded: Reference?
    var showAll = false
    var managing = false
    var history = false
    var failure: String?
    var lastSnoozed: Reference?
    var sending = false
    /// Keep only device IDs. Always resolve titles and device names from
    /// the authorized projection of the current conversation.
    var scopeEdit: HomeScopeCorrection.Edit?
    private enum Section: Hashable {
        case main(Target), history, management
    }
    private var positions = [Section: ScrollPosition]()
    var scroll: Binding<ScrollPosition> {
        let key: Section = history ? .history : managing ? .management : .main(target)
        return Binding(get: { self.positions[key] ?? ScrollPosition(idType: String.self) },
                       set: { self.positions[key] = $0 })
    }
    @ObservationIgnored private var ordinary = [UUID: HomeChatPosition]()
    func ordinaryPosition(for chat: UUID) -> HomeChatPosition {
        if let place = ordinary[chat] { return place }
        let place = HomeChatPosition()
        ordinary[chat] = place
        return place
    }

    private var drafts = [Target: String]()
    private(set) var savedDrafts = [Target]()

    var draft: String {
        get { drafts[target] ?? "" }
        set { update(newValue, for: target) }
    }

    private func update(_ text: String, for target: Target) {
        if text.isEmpty {
            drafts.removeValue(forKey: target)
            savedDrafts.removeAll { $0 == target }
        } else {
            if target != Target(), drafts[target] == nil { savedDrafts.insert(target, at: 0) }
            drafts[target] = text
        }
    }

    func text(for target: Target) -> Binding<String> {
        Binding(get: { self.drafts[target] ?? "" }, set: { self.update($0, for: target) })
    }

    func restoreDraft(_ destination: Target) {
        guard savedDrafts.contains(destination), drafts[destination] != nil else { return }
        overview()
        target = destination
    }

    func overview() {
        target = Target()
        scopeEdit = nil
        history = false
        managing = false
        failure = nil
    }

    func reply(to item: HomeAgentItem, in snapshot: HomeAgentSnapshot) {
        guard snapshot.items.contains(where: Reference(item).matches) else { return }
        let session = snapshot.conversations.first {
            !$0.archived && $0.itemID == item.id && $0.itemVersion == item.version
        }
        overview()
        target = Target(source: Reference(item), conversation: session?.id)
    }

    func select(_ conversation: HomeAgentConversation) {
        overview()
        target.conversation = conversation.id
        if let id = conversation.itemID, let version = conversation.itemVersion {
            target.source = Reference(id: id, version: version)
        }
    }

    func item(in snapshot: HomeAgentSnapshot) -> HomeAgentItem? {
        guard let source = target.source else { return nil }
        return snapshot.items.first { source.matches($0) && ($0.expiresAt ?? .distantFuture) > .now }
    }

    func conversation(in snapshot: HomeAgentSnapshot) -> HomeAgentConversation? {
        guard let id = target.conversation, target.source == nil || item(in: snapshot) != nil else { return nil }
        return snapshot.conversations.first {
            $0.id == id && $0.itemID == target.source?.id && $0.itemVersion == target.source?.version
        }
    }

    func valid(in snapshot: HomeAgentSnapshot) -> Bool {
        if target.source != nil, item(in: snapshot) == nil { return false }
        return target.conversation == nil || conversation(in: snapshot) != nil
    }

    func scopeCorrection(in snapshot: HomeAgentSnapshot) -> HomeScopeCorrection? {
        guard target.source == nil, !history, !managing, let id = target.conversation else { return nil }
        return snapshot.activeCorrection(id)
    }

    func question(in snapshot: HomeAgentSnapshot) -> HomeAgentAction? {
        guard snapshot.settings.enabled, valid(in: snapshot), conversation(in: snapshot)?.archived != true,
              !draft.trimmed.isEmpty else { return nil }
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask, item: item(in: snapshot))
        action.conversationID = target.conversation ?? UUID()
        action.question = draft.trimmed
        action.language = DesktopLocalization.shared.language.resolved == .simplifiedChinese ? "zh" : "en"
        return action
    }
}

extension HomeAgentReading.Reference {
    init(id: String, version: String) { self.id = id; self.version = version }
}

extension HomeAgentItem {
    var title: String {
        switch kind {
        case .meeting:
            guard let eventDate else { return L10n.text("The linked event has changed") }
            let time = HomeAgentCopy.when(eventDate)
            if let previousEventDate {
                let was = HomeAgentCopy.when(previousEventDate)
                if eventDate < previousEventDate { return L10n.text("The event moved up from \(was) to \(time)") }
                return L10n.text("The event moved from \(was) to \(time)")
            }
            return L10n.text("The linked event moved to \(time)")
        case .approval: return L10n.text("An operation needs your approval")
        case .waiting:
            if interrupted == true { return L10n.text("The reply was interrupted when the service stopped") }
            return L10n.text("A task is waiting for you")
        case .connection:
            if count == 1 { return L10n.text("An automation needs a connection restored") }
            return L10n.text("\(count) automations need the same connection restored")
        case .automation: return L10n.text("An automation didn’t finish normally")
        case .dependency: return L10n.text("Another Area paused an automation")
        }
    }

    /// Chat runs use the generic host label "Reply". Only the currently
    /// visible conversation identifies the context of this waiting task.
    func waitingHeading(in state: AppState) -> String? {
        guard kind == .waiting, interrupted != true, let chatID,
              let chat = state.chats.first(where: { $0.id == chatID && $0.archivedAt == nil }),
              !chat.hasLegacySecretaryTitle else { return nil }
        let name = chat.title.trimmed
        guard !name.isEmpty, name.count <= 40, !name.contains(where: \.isNewline) else { return nil }
        return L10n.text("A task in “\(name)” needs your input")
    }

    func impact(in state: AppState) -> String {
        guard kind == .approval || kind == .meeting, let expiresAt else { return impact }
        let deadline = HomeAgentCopy.when(expiresAt)
        if let chatID, let title = state.chats.first(where: { $0.id == chatID && $0.archivedAt == nil })?.title.trimmed,
           !title.isEmpty {
            if expiresWithApproval != true {
                return withQueue(L10n.text("An action in “\(title)” awaits approval. This reminder ends at \(deadline)."))
            }
            return withQueue(L10n.text("An action in “\(title)” needs approval by \(deadline)."))
        }
        if expiresWithApproval != true {
            return withQueue(L10n.text("Approval is pending. This reminder ends at \(deadline)."))
        }
        return withQueue(L10n.text("Approval is pending and expires at \(deadline)."))
    }

    var impact: String { withQueue(advice) }

    private func withQueue(_ advice: String) -> String {
        guard blockedCount > 0, kind == .approval || kind == .meeting || kind == .waiting else { return advice }
        let queued: String
        if queuedMessageID != nil, blockedCount == 1 {
            queued = L10n.text("Your follow-up is queued and hasn’t changed the task.")
        } else {
            queued = blockedCount == 1 ? L10n.text("One more task is queued in this chat.")
                : L10n.text("\(blockedCount) more tasks are queued in this chat.")
        }
        if kind == .waiting, interrupted != true { return queued }
        return advice + " " + queued
    }

    private var advice: String {
        switch kind {
        case .meeting: L10n.text("The related operation still needs your approval. Review it now?")
        case .approval: L10n.text("Review the requested action before deciding.")
        case .waiting:
            interrupted == true ? L10n.text("Opening the task won’t run it again.")
                : L10n.text("Open the task to see what it needs to continue.")
        case .connection: L10n.text("Review the connection in account settings. Check each automation after reconnecting.")
        case .automation: L10n.text("Check its latest result before trying again.")
        case .dependency: L10n.text("The pause was confirmed. Return to the original task to decide what comes next?")
        }
    }

    var nextStep: String {
        switch kind {
        case .meeting, .approval: L10n.text("Open approval")
        case .waiting: L10n.text("Open task")
        case .connection: L10n.text("View connection")
        case .automation: L10n.text("Open Activity")
        case .dependency: L10n.text("Open original task")
        }
    }

    /// No fallback to an old title, operation arguments or a raw identifier.
    func source(in state: AppState, includeChat: Bool = true) -> String {
        let chat = chatID.flatMap { id in state.chats.first { $0.id == id && $0.archivedAt == nil } }
        let area = areaID.flatMap { id in state.areas.first { $0.id == id } }
        let project = projectID.flatMap { id in state.projects.first { $0.id == id && $0.areaID == areaID } }
        let parts = [area?.name, project?.name, includeChat ? chat.map(chatTitle) : nil].compactMap { $0 }.filter { !$0.trimmed.isEmpty }
        if !parts.isEmpty { return parts.joined(separator: "  ›  ") }
        if kind == .connection { return L10n.text("Accounts") }
        if kind == .automation || pageID != nil { return L10n.text("Activity") }
        return L10n.text("Chats")
    }

    var explanation: String {
        switch kind {
        case .meeting:
            if let previousEventDate, let eventDate {
                return L10n.text("The event linked to this approval changed from \(HomeAgentCopy.date(previousEventDate)) to \(HomeAgentCopy.date(eventDate)). The approval is still pending.")
            }
            return L10n.text("The linked event changed while this approval was pending.")
        case .approval: return L10n.text("The original request is awaiting a decision. Reading it here won’t approve it.")
        case .waiting:
            if interrupted == true {
                return L10n.text("The service stopped before the reply finished. Review the original task before deciding whether to continue.")
            }
            return L10n.text("Reading here won’t resume the task.")
        case .connection: return L10n.text("The connection needs authorization again. The affected automations share this connection.")
        case .automation: return L10n.text("The workspace recorded an issue. Open Activity to check the result.")
        case .dependency:
            return L10n.text("The receiving Area confirmed the pause requested by this task. The automation is still paused.")
        }
    }
}
