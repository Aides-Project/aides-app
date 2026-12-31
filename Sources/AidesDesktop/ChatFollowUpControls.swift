import AidesCore
import SwiftUI

extension ChatFollowUpMode {
    var sendLabel: String {
        self == .steer ? L10n.text("Steer the current task") : L10n.text("Queue after the current task")
    }

    var placeholder: String {
        self == .steer ? L10n.text("Add a detail or ask a question…") : L10n.text("Describe the next task…")
    }

    var alternateLabel: String {
        Self.showingShortcut(in: self == .steer ? L10n.text("Queue this message instead (⌘↩)")
                                                : L10n.text("Steer with this message instead (⌘↩)"))
    }
}

struct ChatFollowUpReviewSheet: View {
    let review: ChatFollowUpReview
    let current: Bool
    let decide: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.mode.sendLabel).desktopUIFont(.headline)
            Text(verbatim: review.recipient).textSelection(.enabled)
            Text(L10n.text("Allow this cloud model to receive this follow-up for this task?"))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            ScrollView {
                Text(verbatim: review.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 148).padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            if !current {
                Text(L10n.text("Review this message and the receiving model again."))
                    .foregroundStyle(DesktopWarning())
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { decide(false) }
                    .buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("chat-follow-up-cancel")
                Button(L10n.text("Send Once")) { decide(true) }
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(!current)
                    .accessibilityIdentifier("chat-follow-up-approve")
            }
        }
        .frame(width: 416).padding(20)
    }
}

/// One toolbar slot. Only the alternate Send action owns the busy shortcut.
struct ChatFollowUpButtons: View {
    let mode: ChatFollowUpMode
    let canSend: Bool
    let canStop: Bool
    var allowedModes: [ChatFollowUpMode]? = nil
    var showMode = false
    let send: (ChatFollowUpMode) -> Void
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: stop) {
                Image(systemName: "stop.fill").desktopUIFont(.body, weight: .semibold)
                    .frame(width: 32, height: 32).contentShape(.rect)
            }
            .buttonStyle(ChatToolbarButtonStyle(warning:true))
            .accessibilityLabel(L10n.text("Stop reply"))
            .help(L10n.text("Stop reply"))
            .accessibilityIdentifier("chat-follow-up-stop")
            .disabled(!canStop)

            if allowedModes?.contains(mode.other) != false {
                Button { send(mode.other) } label: {
                    Text(verbatim: mode.other.title + " " + ChatFollowUpMode.alternateShortcut)
                        .desktopUIFont(.caption).fixedSize().padding(.horizontal, 4).frame(minHeight: 28)
                }
                .buttonStyle(ChatToolbarButtonStyle())
                .keyboardShortcut(.return, modifiers:.command)
                .accessibilityLabel(mode.alternateLabel)
                .help(mode.alternateLabel)
                .accessibilityIdentifier("chat-follow-up-alternate")
                .disabled(!canSend)
            }

            if allowedModes?.contains(mode) != false {
                if showMode {
                    Text(verbatim: mode.title + " ↩")
                        .desktopUIFont(.caption, weight: .semibold).fixedSize()
                        .accessibilityHidden(true)
                }
                Button { send(mode) } label: {
                    ChatSendIcon()
                }
                .buttonStyle(ChatSendButtonStyle())
                .accessibilityLabel(mode.sendLabel)
                .help(mode.sendLabel)
                .accessibilityIdentifier("chat-follow-up-send")
                .disabled(!canSend)
            }
        }
    }
}

struct ChatFollowUpReceipts: View {
    @Environment(\.homeReview) private var homeReview
    let workspace: Workspace
    let chatID: UUID
    @ViewState private var expanded = false
    @ViewState private var listHeight: CGFloat = 24

    /// Keep the host's chat-wide acceptance order across different parents.
    static func pending(in state: AppState, chatID: UUID) -> [ChatFollowUp] {
        guard state.supportsChatFollowUps, !state.chatFollowUps.isEmpty else { return [] }
        var waiting = [UUID:ChatFollowUp]()
        for item in state.chatFollowUps where item.chatID == chatID && item.mode == .queue && item.status == .queued {
            if let task = item.queuedTaskID { waiting[task] = item }
        }
        guard !waiting.isEmpty else { return [] }
        return state.tasks.compactMap { task in
            guard task.status == .queued, task.isReply(in:chatID),
                  let item = waiting[task.id], item.id == task.inputMessageID else { return nil }
            return item
        }
    }

    var body: some View {
        let items = Self.pending(in:workspace.state, chatID:chatID)
        if let first = items.first {
            VStack(alignment:.leading, spacing:5) {
                Button { expanded.toggle() } label: {
                    HStack(spacing:6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        Text(verbatim: L10n.text("Queued") + " (\(items.count))")
                            .fixedSize()
                        if !expanded {
                            Text(verbatim:first.text).lineLimit(1).truncationMode(.tail)
                            if items.count > 1 { Text(verbatim:"+\(items.count - 1)").fixedSize() }
                        }
                        Spacer(minLength:0)
                    }.contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help(L10n.text("Review queued messages"))
                .accessibilityIdentifier("chat-follow-up-queue")
                .onChange(of: homeReview?.queueTarget(in: workspace, chat: chatID), initial: true) { _, message in
                    guard let message, items.contains(where: { $0.id == message }) else { return }
                    homeReview?.clear()
                    expanded = true
                }
                if expanded {
                    let rows = VStack(alignment:.leading,spacing:8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            HStack(alignment:.firstTextBaseline, spacing:8) {
                                Text(verbatim:"\(index+1).").monospacedDigit()
                                Text(verbatim:item.text).fixedSize(horizontal:false, vertical:true)
                                    .textSelection(.enabled)
                                Spacer(minLength:0)
                                Button(L10n.text("Withdraw")) {
                                    Task { await workspace.withdrawFollowUp(item) }
                                }
                                .desktopLink()
                                .accessibilityIdentifier("chat-follow-up-withdraw-" + item.id.uuidString)
                                .disabled(workspace.isWorking || ChatSession(workspace) == nil)
                            }
                        }
                    }
                    ScrollView {
                        rows.onGeometryChange(for: CGFloat.self) { min(120, ceil($0.size.height)) }
                            action: { listHeight = $0 }
                    }
                    .frame(height: listHeight)
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            .desktopUIFont(.callout)
            .padding(.horizontal,10).padding(.vertical,6)
            .background(.quaternary.opacity(0.4),in:RoundedRectangle(cornerRadius:9))
        }
    }
}
