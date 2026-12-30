import AidesCore
import SwiftUI

/// Only chosen ranges enter the draft. Opening a chat, changing a picker, or
/// previewing text here has no side effect on the host or on other sources.
struct ChatBrowseSection: View {
    let workspace: Workspace
    let target: ChatTurnTarget
    let offer: AgentToolOffer
    let compatible: Bool
    @Binding var selection: TurnSelection
    @ViewState private var editor: Edit?

    private struct Edit: Identifiable {
        let id = UUID()
        let prior: ChatBrowseSelection?
        let revision: Int
        let baseline: ChatReviewBaseline
    }

    private var choices: [ChatBrowseSelection] { selection.chatBrowse?.chats ?? [] }

    private func edit(_ prior: ChatBrowseSelection?) {
        editor = Edit(prior: prior, revision: workspace.state.revision, baseline: ChatReviewBaseline(selection))
    }

    private func replace(_ prior: ChatBrowseSelection?, with choice: ChatBrowseSelection?) {
        var changed = choices
        if let prior {
            guard let index = changed.firstIndex(of: prior) else { return }
            if let choice { changed[index] = choice } else { changed.remove(at: index) }
        } else if let choice {
            changed.append(choice)
        }
        if let next = selection.selectingChats(changed, offer: offer, reviewer: workspace.state.settings.reviewModelID) {
            selection = next
        }
    }

    var body: some View {
        Section {
            Text(ccText("Choose complete exchanges. The model can see the selected directory and read original messages as needed. You’ll confirm again before sending.",
                        "选择完整问答。模型可以看到所选聊天的目录，并按需查阅原文。发送前还需确认。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
            if let grant = selection.chatBrowse {
                Text(verbatim: grant.desktopLabel).desktopUIFont(.callout, weight: .semibold)
                ForEach(choices, id: \.chat) { choice in
                    if let range = ChatBrowseRange(choice, in: workspace.state) {
                        ChatBrowseSummary(range: range, destination: target.chatID)
                        if let issue = range.sizeIssue(for: target, onlyChat: choices.count == 1) {
                            Text(verbatim: issue).foregroundStyle(DesktopWarning())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(verbatim: ChatAgentToolReview.changed).foregroundStyle(DesktopWarning())
                    }
                    SettingsActions {
                        Button(ccText("Adjust range…", "调整范围…")) { edit(choice) }
                            .disabled(!compatible)
                        Button(ccText("Remove chat", "移除聊天")) { replace(choice, with: nil) }
                    }
                }
                if grant.reviewer != workspace.state.settings.reviewModelID {
                    Text(verbatim: ChatAgentToolReview.changed).foregroundStyle(DesktopWarning())
                }
            }
            if choices.count < ChatBrowseGrant.maxChats && (selection.chatBrowse?.totalTurns ?? 0) < ChatBrowseGrant.maxTurns {
                Button(choices.isEmpty ? ccText("Choose chats…", "选择聊天…") : ccText("Add a chat…", "添加聊天…")) {
                    edit(nil)
                }
                .disabled(!compatible)
                .accessibilityIdentifier("chat-browse-add")
            }
            if !compatible {
                Text(verbatim: ChatAgentToolReview.incompatible)
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
        } header: {
            DesktopSectionHeader(ccText("Browse chat history for this reply", "本次按需浏览聊天记录"))
        }
        .sheet(item: $editor) { edit in
            if edit.revision == workspace.state.revision, edit.baseline.matches(selection),
               compatible, target.verifiesAgentToolOffer(offer, in: workspace) {
                ChatBrowseEditor(state: workspace.state, target: target, prior: edit.prior,
                                 other: choices.filter { $0.chat != edit.prior?.chat }) { next in
                    guard editor?.id == edit.id, edit.revision == workspace.state.revision,
                          edit.baseline.matches(selection), compatible,
                          target.verifiesAgentToolOffer(offer, in: workspace) else { return }
                    replace(edit.prior, with: next)
                    editor = nil
                }
            } else {
                VStack {
                    Text(verbatim: ChatAgentToolReview.changed)
                    Button(L10n.text("Cancel")) { editor = nil }.keyboardShortcut(.cancelAction)
                }.padding()
            }
        }
    }
}

private struct ChatBrowseEditor: View {
    let state: AppState
    let target: ChatTurnTarget
    let prior: ChatBrowseSelection?
    let other: [ChatBrowseSelection]
    let use: (ChatBrowseSelection) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var source: UUID?
    @ViewState private var adjusted: ChatBrowseBounds?
    private var bounds: ChatBrowseBounds { adjusted ?? ChatBrowseBounds(prior: prior) }

    private var remaining: Int { ChatBrowseGrant.maxTurns - other.reduce(0) { $0 + $1.turns } }

    private var chats: [DesktopOption<UUID?>] {
        let names = ChatReferenceNames(state)
        let taken = Set(other.map(\.chat))
        var list = [DesktopOption<UUID?>(nil, ccText("Choose a chat", "选择聊天"))]
        for chat in state.chats where chat.archivedAt == nil && chat.role == .task &&
            !taken.contains(chat.id) && (prior == nil || prior?.chat == chat.id) && chat.messages.count >= 2 {
            guard chat.messages.indices.dropLast().contains(where: {
                chat.messages[$0].role == .user && chat.messages[$0 + 1].role == .assistant
            }) else { continue }
            let here = chat.id == target.chatID ? ccText("This chat · ", "本聊天 · ") : ""
            list.append(DesktopOption(Optional(chat.id), here + names.title(chat),
                                      detail: ChatBrowseRange.location(of: chat, in: state)))
        }
        return list
    }

    private struct Pair {
        let user, reply: UUID
        let label: String
    }

    private func pairs(_ chat: Chat) -> [Pair] {
        var number = 0
        var result = [Pair]()
        for index in chat.messages.indices.dropLast() where chat.messages[index].role == .user {
            number += 1
            let user = chat.messages[index], reply = chat.messages[index + 1]
            guard reply.role == .assistant, ChatTurnSources.mayReference(user), ChatTurnSources.mayReference(reply),
                  user.attachments?.isEmpty != false, reply.attachments?.isEmpty != false,
                  user.notificationKind == nil, reply.notificationKind == nil,
                  user.presentation == nil, reply.presentation == nil else { continue }
            let snippet = String(user.text.prefix(42)).replacingOccurrences(of: "\n", with: " ")
            result.append(Pair(user: user.id, reply: reply.id, label: "\(number). \(snippet)"))
        }
        return result
    }

    var body: some View {
        let current = state.chats.first { $0.id == (source ?? prior?.chat) }
        let pairs = current.map { self.pairs($0) } ?? []
        let range = current.flatMap { bounds.proposed(in: $0, state: state, remaining: remaining) }
        let issue = range?.sizeIssue(for: target, onlyChat: other.isEmpty)
        VStack(alignment: .leading, spacing: 10) {
            DesktopSectionHeader(ccText("Choose a chat and range", "选择聊天和范围"))
            Text(verbatim: ccText("Up to \(ChatBrowseGrant.maxChats) chats and \(ChatBrowseGrant.maxTurns) exchanges in total. You can select up to \(remaining) exchanges here.",
                                  "最多选择 \(ChatBrowseGrant.maxChats) 个聊天，合计 \(ChatBrowseGrant.maxTurns) 轮。这里还可选 \(remaining) 轮。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
            DesktopPicker(L10n.text("Chat"), selection: Binding(
                get: { source ?? prior?.chat },
                set: { source = $0; adjusted = nil }
            ), options: chats)
            .disabled(prior != nil)
            .accessibilityIdentifier("chat-browse-chat")
            if let current {
                if !pairs.isEmpty {
                    let empty = DesktopOption<UUID?>(nil, ccText("Choose a first exchange", "选择首轮"))
                    DesktopPicker(ccText("First exchange", "首轮"), selection: Binding(
                        get: { bounds.firstUser }, set: { adjusted = ChatBrowseBounds(startingAt: $0, in: current) }
                    ), options: [empty] + pairs.map { DesktopOption(Optional($0.user), $0.label) })
                    .accessibilityIdentifier("chat-browse-first")
                    if let first = pairs.firstIndex(where: { $0.user == bounds.firstUser }), let last = bounds.lastReply {
                        DesktopPicker(ccText("Last exchange", "末轮"), selection: Binding(
                            get: { last }, set: { value in
                                var next = bounds
                                next.lastReply = value
                                adjusted = next
                            }
                        ), options: pairs[first...].prefix(remaining).map { DesktopOption($0.reply, $0.label) })
                        .accessibilityIdentifier("chat-browse-last")
                    }
                }
                if let range {
                    ChatBrowseSummary(range: range, destination: target.chatID)
                    if let issue {
                        Text(verbatim: issue).foregroundStyle(DesktopWarning())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ScrollView { ChatBrowseTranscript(range: range) }
                } else if bounds.firstUser == nil && !pairs.isEmpty {
                    Text(ccText("Choose the first exchange, then change the last exchange to include more.",
                                "先选择首轮。如需更多问答，再调整末轮。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                } else {
                    Text(ccText("Choose consecutive, complete text exchanges within the limit. Unavailable messages can’t be skipped.",
                                "请选择限额内连续且完整的纯文字问答。范围内有不可用的消息时，请重新选段。"))
                        .foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(prior == nil ? ccText("Add range", "加入选段") : ccText("Update range", "更新选段")) {
                    if let range, issue == nil { use(range.selection) }
                }.disabled(range == nil || issue != nil).buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("chat-browse-use")
            }
        }
        .desktopUIFont(.body).padding(16).managementSheetSize().privacySensitive()
    }
}

private struct ChatBrowseSummary: View {
    let range: ChatBrowseRange
    let destination: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let here = range.id == destination ? ccText("This chat · ", "本聊天 · ") : ""
            Text(verbatim: here + range.displayTitle).desktopUIFont(.body, weight: .semibold)
            Text(verbatim: range.location).foregroundStyle(DesktopSecondary())
            Text(verbatim: range.label).desktopUIFont(.callout)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ChatBrowseTranscript: View {
    let range: ChatBrowseRange
    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(range.messages) { message in
                Text(message.role == .user ? ccText("You", "你") : ccText("Assistant", "助手"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                Text(verbatim: message.text).desktopContentFont().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.id(range.selection.digest)
    }
}

struct ChatBrowseReview: View {
    let ranges: [ChatBrowseRange]
    let destination: UUID
    let reviewer: ChatBrowseReviewer?

    nonisolated static var stop: String {
        ccText("Stop the reply to end history access. Already sent text cannot be recalled.",
               "停止回复即可终止本次聊天记录访问。已发送的内容无法撤回。")
    }

    var body: some View {
        Text(ccText("The model can receive your message, each selected chat’s title, area, project and message count, and any original text in these ranges. It may read some or all of them.",
                    "模型可收到本条消息、所选聊天的标题、区域、项目、消息条数，以及下列范围内的原文。它可以查阅其中一部分或全部。"))
            .desktopUIFont(.callout)
        if let reviewer {
            Text(verbatim: ccText("Before each cloud request, \(reviewer.name) reviews the proposed content on this Mac. These local checks are separate.",
                                  "每次发送到云端前，\(reviewer.name) 会在这台 Mac 上审核拟发送的内容。本机审核另计。"))
                .desktopUIFont(.callout)
        }
        Text(ccText("Up to 3 lookups and 4 cloud model requests including the reply. Extra requests and longer inputs may use your allowance or incur charges.",
                    "最多可查阅 3 次，含答复最多请求云端模型 4 次。额外请求和较长的输入可能占用额度或产生费用。"))
            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        ForEach(ranges) { range in
            Divider()
            ChatBrowseSummary(range: range, destination: destination)
            DisclosureGroup(ccText("Review original messages", "核对原文")) {
                ChatBrowseTranscript(range: range)
            }
        }
    }
}
