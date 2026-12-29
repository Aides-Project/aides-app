import AidesCore
import SwiftUI

/// Local preview only. Confirmation still goes through the normal one-turn
/// picker and the subscription approval for the actual outgoing message.
struct ConversationRangePicker: View {
    let workspace: Workspace
    let chat: Chat
    let target: ChatTurnTarget
    let revision: Int
    let recipient: String
    let allowsShort: Bool
    @Binding var selection: TurnSelection
    @Binding var choosing: Bool
    @ViewState private var startID: UUID?
    @ViewState private var count = 1
    @ViewState private var checking = false
    @ViewState private var failed = false
    @ViewState private var tooLarge = false
    @ViewState private var operation: Task<Void, Never>?

    private var proposed: ReviewedInterval? {
        guard let id = startID, let index = chat.messages.firstIndex(where: { $0.id == id }),
              index + count * 2 <= chat.messages.count else { return nil }
        return ReviewedInterval(chat: chat, messages: chat.messages[index..<(index + count * 2)], route: target.route)
    }

    var body: some View {
        Section {
            if choosing || selection.reviewedInterval != nil {
                Text(verbatim: ccText("Send once to \(recipient) with \(target.route.model).",
                                      "仅本次发送给 \(recipient)，使用 \(target.route.model)。"))
                Text(ccText("Only the selected exchanges and your new message will be sent as chat content. No other turns will be added. If the range is unavailable or too long, nothing is sent.",
                            "聊天内容只包含所选问答和新消息，不会自动加入其他轮次。整段不可用或超限时不会发送。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                if workspace.state.settings.reviewModelID != nil {
                    Text(L10n.text("Your local review model checks the proposed text before it goes to the cloud and can block sending."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                if choosing { choices.disabled(checking) }
                if let interval = selection.reviewedInterval ?? proposed, let first = interval.start(in: chat) {
                    Text(verbatim: interval.summary(in: chat))
                        .desktopUIFont(.body, weight: .semibold)
                    DisclosureGroup(ccText("Preview all \(interval.ids.count) messages", "预览全部 \(interval.ids.count) 条消息")) {
                        ForEach(chat.messages[first..<(first + interval.ids.count)]) { message in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(message.role == .user ? ccText("You", "你") : ccText("Assistant", "助手"))
                                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                Text(verbatim: message.text).desktopContentFont().textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if choosing {
                        Button(ccText("Check on host", "在主机上核对")) { check(interval) }
                            .disabled(checking)
                            .accessibilityIdentifier("chat-interval-check")
                    } else {
                        Text(ccText("Full range confirmed. Permissions and capacity are checked again before sending.",
                                    "已核对整段原文。发送前还会检查权限和容量。"))
                    }
                } else if startID != nil || selection.reviewedInterval != nil {
                    Text(ccText("Choose consecutive, complete text exchanges with up to 4,096 bytes per message.",
                                "请选择连续且完整的纯文字问答，每条消息最多 4,096 字节。"))
                        .foregroundStyle(DesktopWarning())
                }
                if tooLarge {
                    Text(ccText("This text exceeds the model’s input budget. Select fewer turns.",
                                "原文已超出当前模型的输入额度，请减少轮数。"))
                        .foregroundStyle(DesktopWarning())
                } else if failed {
                    Text(ccText("The host could not verify every turn for this account and model. Review the range and access.",
                                "主机无法确认每轮都可供当前账号和模型使用。请检查所选范围与访问权限。"))
                        .foregroundStyle(DesktopWarning())
                }
                Button(choosing ? L10n.text("Cancel") : ccText("Remove range", "移除这段对话")) {
                    operation?.cancel()
                    selection = target.initialSelection(revision)
                    choosing = false
                    failed = false
                    checking = false
                    tooLarge = false
                    startID = nil
                }
            } else {
                Button(ccText("Use only a range from this chat…", "只用本聊天的一段原文…")) {
                    count = allowsShort ? 1 : ReviewedInterval.legacyMinimum
                    choosing = true
                }.accessibilityIdentifier("chat-select-interval")
            }
        }.onDisappear {
            operation?.cancel()
            checking = false
        }
    }

    @ViewBuilder private var choices: some View {
        let users = chat.messages.filter { $0.role == .user }
        let none = DesktopOption<UUID?>(nil, ccText("Choose a turn", "选择起点"))
        DesktopPicker(ccText("Start with", "起始轮次"), selection: $startID, options: [none] + users.enumerated().map { index, message in
            DesktopOption(Optional(message.id), "\(index + 1). " + (message.privateReplyExpiry == nil ? String(message.text.prefix(42)) : ccText("Unavailable", "不可用")))
        })
        .onChange(of: startID) { _, _ in failed = false; tooLarge = false }
        DesktopPicker(ccText("Number of turns", "连续轮数"), selection: $count,
                      options: ReviewedInterval.turns.filter { allowsShort || $0 >= ReviewedInterval.legacyMinimum }.map { DesktopOption($0, String($0)) })
            .onChange(of: count) { _, _ in failed = false; tooLarge = false }
    }

    private func check(_ range: ReviewedInterval) {
        guard !checking, !selection.hasChoices, choosing else { return }
        var request = OptionsRequest(chat)
        request.reviewInterval = range
        let initial = workspace.state.revision
        checking = true
        failed = false
        tooLarge = false
        operation = Task { @MainActor in
            defer { if !Task.isCancelled { checking = false } }
            do {
                let options: ContextOptions = try await workspace.authenticated().post(["context", "options"], body: request)
                guard !Task.isCancelled, choosing, !selection.hasChoices, proposed == range else { return }
                var next = target.initialSelection(revision)
                next.reviewedInterval = range
                next.workspaceSources = options.intervalSources
                guard initial == workspace.state.revision, options.revision == revision,
                      target.sameReview(as: ChatTurnTarget(workspace, chat: chat,
                          model: workspace.state.models.first(where: { $0.id == target.route.modelID }))),
                      target.accepts(next, in: options),
                      WorkspaceLookup.available(next, from: target.area, in: workspace.state) else {
                    failed = true
                    return
                }
                selection = next
                choosing = false
            } catch ServerError.response(413, _) {
                if !Task.isCancelled { tooLarge = true }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
