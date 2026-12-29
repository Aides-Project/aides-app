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
    let allowsStart: Bool
    @Binding var selection: TurnSelection
    @Binding var choosing: Bool
    @ViewState private var localSearch = ""
    @ViewState private var startID: UUID?
    @ViewState private var count = 1
    @ViewState private var confirmedPrefix: ReviewedInterval?
    @ViewState private var checking = false
    @ViewState private var failed = false
    @ViewState private var tooLarge = false
    @ViewState private var operation: Task<Void, Never>?

    private var proposed: ReviewedInterval? {
        guard let id = startID, let index = chat.messages.firstIndex(where: { $0.id == id }),
              index + count * 2 <= chat.messages.count else { return nil }
        if allowsStart, index == 0, let confirmedPrefix, confirmedPrefix.route == target.route,
           confirmedPrefix.ids.count == count * 2, confirmedPrefix.start(in:chat) == 0 {
            return confirmedPrefix
        }
        return ReviewedInterval(chat: chat, messages: chat.messages[index..<(index + count * 2)], route: target.route)
    }

    var body: some View {
        Section {
            if choosing || selection.reviewedInterval != nil {
                Text(verbatim: ccText("Send once to \(recipient) with \(target.route.model).",
                                      "仅本次发送给 \(recipient)，使用 \(target.route.model)。"))
                Text(ccText("Only the selected exchanges and your new message will be sent. No other turns or extra lookups. If the range is unavailable or too long, nothing is sent.",
                            "只发送所选问答和新消息，不含其他轮次，也不额外查找。整段不可用或超限时不会发送。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                if workspace.state.settings.reviewModelID != nil {
                    Text(L10n.text("Your local review model checks the proposed text before it goes to the cloud and can block sending."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                if choosing {
                    if selection.lookup {
                        Text(ccText("Using this range instead of lookups replaces automatic chat history. Cancel to keep your current choices.",
                                    "使用选段将替代本次额外查找和自动聊天记录。取消可保留原选择。"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    choices.disabled(checking)
                }
                if let interval = selection.reviewedInterval ?? proposed, let first = interval.start(in: chat) {
                    Text(verbatim: interval.summary(in: chat) + ccText(", \(interval.ids.count) messages", "，共 \(interval.ids.count) 条消息"))
                        .desktopUIFont(.body, weight: .semibold)
                    if choosing && allowsStart && first == 0 {
                        Toggle(isOn: Binding(get: { interval.confirmedStart == true }, set: { enabled in
                            confirmedPrefix = enabled ? ReviewedInterval(chat:chat, messages:chat.messages.prefix(interval.ids.count),
                                                                        route:target.route, confirmStart:true) : nil
                        })) {
                            Text(ccText("Tell the model this selection starts with the first turn of this chat.",
                                        "告知模型，选段从本聊天第一轮开始。"))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(checking)
                        .accessibilityIdentifier("chat-interval-confirm-start")
                    } else if interval.confirmedStart == true {
                        Text(ccText("When sent, the model will be told that this selection starts with the first turn of this chat.",
                                    "发送时会告知模型，选段从本聊天第一轮开始。"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    DisclosureGroup(ccText("Preview all \(interval.ids.count) messages", "预览全部 \(interval.ids.count) 条消息")) {
                        transcript(chat.messages[first..<(first + interval.ids.count)])
                    }
                    if choosing {
                        neighbour(interval, first: first, before: true)
                        neighbour(interval, first: first, before: false)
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
                Button(choosing ? ccText("Cancel range selection", "取消选段") : ccText("Remove range", "移除这段对话")) {
                    operation?.cancel()
                    if !choosing { selection = target.initialSelection(revision) }
                    localSearch = ""
                    choosing = false
                    failed = false
                    checking = false
                    tooLarge = false
                    startID = nil
                    confirmedPrefix = nil
                }
                .accessibilityIdentifier("chat-interval-cancel")
            } else {
                Button(selection.lookup
                       ? ccText("Review earlier turns instead of looking up…", "查看早前问答，改用选段…")
                       : ccText("Use only a range from this chat…", "只用本聊天的一段原文…")) {
                    confirmedPrefix = nil
                    count = allowsShort ? 1 : ReviewedInterval.legacyMinimum
                    choosing = true
                }.accessibilityIdentifier("chat-select-interval")
                Text(ccText("A range replaces recent turns. To add references instead, choose messages in workspace search. Recent turns may also be sent if they fit.",
                            "选段会替代近期对话。如需追加引用，请在工作区搜索中逐条选择消息。额度允许时，仍可能发送近期对话。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-interval-alternative")
            }
        }
        .onChange(of:startID) { _, _ in confirmedPrefix = nil }
        .onChange(of:count) { _, _ in confirmedPrefix = nil }
        .onChange(of:target.route) { _, _ in confirmedPrefix = nil }
        .onDisappear {
            confirmedPrefix = nil
            operation?.cancel()
            checking = false
        }
    }

    @ViewBuilder private func neighbour(_ interval: ReviewedInterval, first: Int, before: Bool) -> some View {
        if let wider = LocalTurnPreview.extending(interval, in: chat, before: before) {
            let begin = before ? first - 2 : first + interval.ids.count
            let preview = before ? ccText("Previous exchange (not selected)", "查看上一轮（未选）")
                                 : ccText("Next exchange (not selected)", "查看下一轮（未选）")
            DisclosureGroup(preview) {
                transcript(chat.messages[begin..<(begin + 2)])
                Button(before ? ccText("Include previous exchange", "加入上一轮")
                              : ccText("Include next exchange", "加入下一轮")) {
                    startID = wider.ids.first
                    count = wider.ids.count / 2
                }
                .accessibilityIdentifier(before ? "chat-interval-prepend" : "chat-interval-append")
                .disabled(checking)
            }
            .id(chat.messages[begin].id)
            .accessibilityIdentifier(before ? "chat-interval-previous" : "chat-interval-next")
        }
    }

    private func transcript(_ messages: ArraySlice<Message>) -> some View {
        ForEach(messages) { message in
            VStack(alignment: .leading, spacing: 4) {
                Text(message.role == .user ? ccText("You", "你") : ccText("Assistant", "助手"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(verbatim: message.text).desktopContentFont().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if !allowsShort {
            Text(verbatim: ccText("This host requires at least \(ReviewedInterval.legacyMinimum) consecutive exchanges.",
                                "当前主机至少需要连续 \(ReviewedInterval.legacyMinimum) 轮完整问答。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        TextField(ccText("Search this chat on this Mac", "在这台 Mac 上搜索本聊天的问答"), text: $localSearch)
            .submitScope()
            .desktopInput(.search)
            .accessibilityIdentifier("chat-interval-search")
            .onChange(of: localSearch) { _, _ in startID = nil; failed = false; tooLarge = false }
        let matches = LocalTurnPreview.starts(in: chat, matching: localSearch, keeping: startID)
        let none = DesktopOption<UUID?>(nil, ccText("Choose a turn", "选择起点"))
        if matches.isEmpty {
            Text(ccText("No complete text exchange here. Change the search or check the original chat.",
                        "未找到可选的完整文字问答。请调整搜索或回到原对话核对。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        DesktopPicker(ccText("Start with", "起始轮次"), selection: $startID, options: [none] + matches.map { item in
            let speaker = item.role == .assistant ? ccText("Assistant", "助手") : ccText("You", "你")
            return DesktopOption(Optional(item.id), "\(item.number). \(speaker)  \(item.excerpt)")
        })
        .accessibilityIdentifier("chat-interval-start")
        .onChange(of: startID) { _, _ in failed = false; tooLarge = false }
        DesktopPicker(ccText("Number of turns", "连续轮数"), selection: $count,
                      options: ReviewedInterval.turns.filter { allowsShort || $0 >= ReviewedInterval.legacyMinimum }.map { DesktopOption($0, String($0)) })
            .accessibilityIdentifier("chat-interval-count")
            .onChange(of: count) { _, _ in failed = false; tooLarge = false }
    }

    private func check(_ range: ReviewedInterval) {
        guard !checking, ChatHistoryReview.mayReviewInterval(selection), choosing else { return }
        let previous = ChatReviewBaseline(selection)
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
                guard !Task.isCancelled, choosing, previous.matches(selection), proposed == range else { return }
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
                localSearch = ""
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

/// An index into this window's copy of a single chat. No search string,
/// preview, or adjacent message is sent to find possible starting points.
/// A reply hit points to the original question so it cannot be picked alone.
struct LocalTurnPreview {
    let number: Int
    let id: UUID
    let role: MessageRole
    let excerpt: String

    // Never skip over an unavailable pair to fill the requested length.
    static func extending(_ interval: ReviewedInterval, in chat: Chat, before: Bool) -> ReviewedInterval? {
        guard let first = interval.start(in: chat) else { return nil }
        let start = before ? first - 2 : first
        let end = start + interval.ids.count + 2
        guard start >= 0, end <= chat.messages.count else { return nil }
        return ReviewedInterval(chat: chat, messages: chat.messages[start..<end], route: interval.route)
    }

    static func starts(in chat: Chat, matching input: String, keeping selected: UUID? = nil) -> [Self] {
        guard chat.archivedAt == nil else { return [] }
        let query = input.trimmed
        var index = 0
        var matches = [Self]()
        for i in chat.messages.indices where chat.messages[i].role == .user {
            index += 1
            guard i + 1 < chat.messages.count else { continue }
            let question = chat.messages[i], reply = chat.messages[i + 1]
            guard ReviewedInterval.supports(question, as: .user), ReviewedInterval.supports(reply, as: .assistant) else { continue }
            let hit: (Message, String.Index)?
            if query.isEmpty {
                hit = nil
            } else if let range = question.text.localizedStandardRange(of: query) {
                hit = (question, range.lowerBound)
            } else if let range = reply.text.localizedStandardRange(of: query) {
                hit = (reply, range.lowerBound)
            } else {
                guard selected == question.id else { continue }
                hit = nil
            }
            let text = hit?.0.text ?? question.text
            let start = hit.flatMap { text.index($0.1, offsetBy: -10, limitedBy: text.startIndex) } ?? text.startIndex
            let summary = (start == text.startIndex ? "" : "…") + text[start...].prefix(42)
            matches.append(Self(number: index, id: question.id, role: hit?.0.role ?? .user,
                                excerpt: String(summary).replacingOccurrences(of: "\n", with: " ")))
        }
        return matches
    }
}
