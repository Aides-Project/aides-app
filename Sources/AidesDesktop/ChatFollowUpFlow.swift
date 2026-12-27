import AidesCore
import SwiftUI

/// Render the host's receipt snapshot under the original user turn. Do not
/// insert steering messages into chat history or create synthetic answers.
struct ChatFollowUpFlow {
    private(set) var byOrigin = [UUID: [ChatFollowUp]]()
    private var pending = Set<UUID>()
    private var queuedTasks = Set<UUID>()
    private(set) var tail = [Change]()

    /// Scroll changes need identities and milestones, not another copy of the text.
    struct Change: Equatable {
        let id: UUID
        let status: ChatFollowUpStatus
        let answered: Bool
        let continued: Bool
    }

    init(chat: Chat, state: AppState, workspaceID: UUID? = nil) {
        guard state.supportsChatFollowUps, !state.chatFollowUps.isEmpty else { return }
        let entries = state.chatFollowUps.filter { $0.chatID == chat.id && $0.sequence > 0 }
        guard !entries.isEmpty else { return }
        let ids = Set(entries.map(\.taskID))
        var origins = [UUID:UUID]()
        var answers = [UUID:String]()
        var users = Set<UUID>()
        for task in state.tasks where ids.contains(task.id) && task.isReply(in:chat.id) {
            origins[task.id] = task.inputMessageID
        }
        for message in chat.messages {
            if message.role == .user { users.insert(message.id) }
            if message.role == .assistant, ids.contains(message.id) { answers[message.id] = message.text }
        }
        var steering = [ChatFollowUp]()
        for entry in entries where origins[entry.taskID] == entry.originMessageID && users.contains(entry.originMessageID) {
            switch entry.mode {
            case .queue:
                guard let child = entry.queuedTaskID, entry.status != .started else { continue }
                pending.insert(entry.id)
                queuedTasks.insert(child)
            case .steer:
                guard entry.queuedTaskID == nil, !users.contains(entry.id),
                      [.received,.applied,.unapplied].contains(entry.status) else { continue }
                steering.append(entry)
            }
        }
        // Replaying the same receipt is harmless. A conflicting identity or
        // ordinal is never resolved by array order or by looking at the prose.
        let unique = Dictionary(grouping:steering, by:\.id).values.compactMap { group in
            group.first.flatMap { first in group.allSatisfy { $0 == first } ? first : nil }
        }
        for (origin, group) in Dictionary(grouping:unique, by:\.originMessageID) {
            guard Set(group.map(\.taskID)).count == 1 else { continue }
            let slots = Dictionary(grouping:group, by:\.sequence)
            var ordered = [ChatFollowUp]()
            var previous: TaskProgress?
            for var entry in group.sorted(by:{ $0.sequence < $1.sequence }) where slots[entry.sequence]?.count == 1 {
                if let event = entry.progress {
                    if event.workspaceID != workspaceID || event.sequence <= 0 || event.taskID != entry.taskID ||
                        event.chatID != entry.chatID || event.originMessageID != origin ||
                        !event.matchesFollowUpTarget(entry.attemptID) {
                        // A progress-derived answer must not survive a scope mismatch.
                        entry.progress = nil
                        entry.answer = nil
                        entry.continued = nil
                    } else if previous?.sequence == event.sequence {
                        entry.progress = nil
                    } else {
                        previous = event
                    }
                } else if entry.status != .applied {
                    entry.answer = nil
                    entry.continued = nil
                }
                // The host can answer a progress question while approval is
                // pending. That observation does not mean work has resumed.
                if entry.status == .received { entry.continued = nil }
                // A separate question can fail validation while its original
                // task continues. Never render an answer for this disposition.
                if entry.status == .unapplied && entry.continued != nil { entry.answer = nil }
                if entry.answer == answers[entry.taskID] { entry.answer = nil }
                ordered.append(entry)
            }
            if !ordered.isEmpty { byOrigin[origin] = ordered }
        }
        // Always follow the last *visible turn*. Looking backwards for any
        // receipt would resurrect an old group when this turn has none.
        let latest = chat.messages.last { $0.role == .user && !pending.contains($0.id) }
        if let latest, let rows = byOrigin[latest.id] {
            tail = rows.map { Change(id:$0.id,status:$0.status,answered:$0.answer != nil,continued:$0.continued == true) }
        }
    }

    func visibleMessages(in messages: [Message]) -> [Message] {
        guard !pending.isEmpty else { return messages }
        return messages.filter { $0.role != .user || !pending.contains($0.id) }
    }

    func visibleTasks(in tasks: [RunSummary]) -> [RunSummary] {
        guard !queuedTasks.isEmpty else { return tasks }
        return tasks.filter { !queuedTasks.contains($0.id) }
    }
}

struct ChatFollowUpSegments: View {
    let entries: [ChatFollowUp]

    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.selectionContext) private var selection

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        VStack(alignment:.leading, spacing:metrics.turnGap) {
            ForEach(entries) { entry in
                VStack(alignment:.leading, spacing:metrics.actionsGap) {
                    if let event = entry.progress, event.hasStep || event.status == .waiting {
                        milestone(Self.historicalTitle(for:event), icon:"clock")
                            .accessibilityIdentifier("chat-steer-step-" + entry.id.uuidString)
                    }
                    ChatQuestionLayout(metrics:metrics) {
                        SelectionText(entry.text,style:.bubble,foreground:palette.bubble.foreground)
                            .fixedSize(horizontal:false, vertical:true)
                            .padding(.horizontal,metrics.bodySize)
                            .padding(.vertical,metrics.bubbleVerticalInset)
                            .background(palette.bubble.background, in:.rect(cornerRadius:metrics.bubbleRadius))
                            .accessibilityIdentifier("chat-steer-user-" + entry.id.uuidString)
                    }
                    HStack(spacing: 4) {
                        Text(verbatim:Self.status(entry))
                            .desktopUIFont(.caption)
                            .foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal:false,vertical:true)
                            .accessibilityIdentifier("chat-steer-status-" + entry.id.uuidString)
                        if entry.status == .unapplied, entry.continued == nil, let selection {
                            ChatCopyButton(value: entry.text, label: ccText("Copy follow-up","复制追加消息")) {
                                selection.active() && selection.workspace.state.chatFollowUps.contains {
                                    $0.id == entry.id && $0.taskID == entry.taskID && $0.chatID == entry.chatID &&
                                        $0.status == .unapplied && $0.text == entry.text
                                }
                            }
                            .accessibilityIdentifier("chat-steer-copy-" + entry.id.uuidString)
                        }
                    }
                    .frame(maxWidth:.infinity,alignment:.trailing)
                    if let text = entry.answer, !text.isEmpty {
                        // An intermediate answer is a host-vetted text field.
                        // Never infer a component, citation or tool from it.
                        ChatMarkdownView(source:text)
                            .padding(.top,metrics.actionsGap)
                            .accessibilityIdentifier("chat-steer-answer-" + entry.id.uuidString)
                    }
                    if entry.continued == true {
                        milestone(ccText("Continued the original task","已继续原任务"), icon:"arrow.turn.down.right")
                            .accessibilityIdentifier("chat-steer-continued-" + entry.id.uuidString)
                    }
                }
                .chatSelectionGroup(entry.id)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .padding(.top,metrics.replyGap)
    }

    static func historicalTitle(for event: TaskProgress) -> String {
        // The ledger uses the same generic interruption for approval and
        // recovery. Only the live review or a host answer names the reason.
        if event.status == .waiting, event.reason == nil || event.reason == .interrupted {
            return ccText("Task was waiting", "当时正在等待处理")
        }
        return L10n.text(event.headline)
    }

    static func status(_ entry: ChatFollowUp) -> String {
        switch entry.status {
        case .received: ccText("Received · Pending next step","已追加 · 等待下一步")
        case .applied where entry.continued == false: ccText("Side question answered","插问已答复")
        case .applied: ccText("Applied","已采纳")
        case .unapplied where entry.continued != nil:
            ccText("No verified answer to the side question","插问没有可核验的答复")
        default: ccText("Not applied · Send again if still needed","未采纳 · 如仍需要，请重新发送")
        }
    }

    private func milestone(_ title:String, icon:String) -> some View {
        Label { Text(verbatim:title) } icon: { Image(systemName:icon) }
            .desktopUIFont(.caption)
            .foregroundStyle(DesktopSecondary())
            .fixedSize(horizontal:false,vertical:true)
    }
}
