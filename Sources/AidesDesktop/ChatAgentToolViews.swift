import AidesCore
import SwiftUI

private enum ToolNotice {
    static var web: String { ccText("Web search and browsing", "网页搜索与浏览") }
    static var terminal: String { ccText("Full terminal access", "完整终端权限") }

    static func search(_ offer: AgentToolOffer) -> String {
        ccText("\(offer.searchProvider) receives search terms. Sites receive the HTTPS addresses requested, including any query parameters.",
               "\(offer.searchProvider) 会收到搜索词。网站会收到所访问的 HTTPS 网址和其中的查询参数。")
    }

    static var shell: String {
        ccText("The model can run commands with this account’s full permissions, read sensitive files, change or delete data, and access the internet even when web browsing is off.",
               "模型可使用此账户的完整权限运行命令、读取敏感文件、修改或删除数据。即使关闭网页浏览，终端仍可联网。")
    }

    static var offline: String {
        ccText("A local model can use this Mac’s terminal. If you require no network access, full terminal access is unavailable.",
               "本机模型可使用这台 Mac 的终端。如果要求禁止联网，就不能启用完整终端。")
    }

    static var budget: String {
        ccText("A direct reply uses one model request. The model may take up to 6 tool steps and 7 requests in total, including the reply. Local review is separate.",
               "直接回复只需 1 次模型请求。模型最多可使用工具 6 步，含最终答复共计最多 7 次模型请求。本机复核另计。")
    }

    static var both: String {
        ccText("After visiting the web, each terminal command or input needs your approval. After using the terminal, each web request needs your approval.",
               "访问网页或搜索后，每条终端命令或输入都要再经你确认。使用终端后，每次网页请求也要单独确认。")
    }

    static func results(terminal: Bool, cloud: Bool) -> String {
        let scope = terminal
            ? ccText("The model receives this message and tool results, including command output.",
                     "模型会收到本条消息和工具结果，包括命令输出。")
            : ccText("The model receives this message, search results and page text.",
                     "模型会收到本条消息、搜索结果和网页正文。")
        let reviewed = scope + ccText(" Earlier messages and workspace content aren’t automatically included with this message.",
                                     "发送本条消息时，不会自动附上聊天记录或工作区资料。")
        return cloud ? reviewed + ccText(" Extra model requests may use your allowance or incur charges.",
                                         "额外的模型请求可能占用额度或产生费用。") : reviewed
    }

    static var stop: String {
        ccText("Stop the reply to end tool access. This cannot undo changes or recall data already sent.",
               "停止回复即可终止本次工具权限。已执行的更改和已发送的数据无法撤回。")
    }

    static func label(web: Bool, terminal: Bool) -> String {
        web && terminal ? ccText("Web and full terminal access", "网页与完整终端权限") : (terminal ? self.terminal : self.web)
    }
}

extension AgentToolGrant {
    var desktopLabel: String { ToolNotice.label(web: web, terminal: terminal) }
}

/// This form only stages the choice. It cannot issue a proof or submit a message.
struct ChatAgentToolSection: View {
    let offer: AgentToolOffer
    let host: String
    let compatible: Bool
    @Binding var selection: TurnSelection

    private var web: Bool { selection.agentTools?.web == true }
    private var terminal: Bool { selection.agentTools?.terminal == true }

    var body: some View {
        Section {
            SettingsDetail(ccText("This Mac", "这台 Mac"), value: host + " · " + offer.account)
            Toggle(ToolNotice.web, isOn: Binding(
                get: { web }, set: { selection.chooseAgentTools(offer, web: $0, terminal: terminal) }
            ))
            .disabled(!compatible && !web)
            .accessibilityIdentifier("chat-agent-web")
            Text(verbatim: ToolNotice.search(offer))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
            Toggle(ToolNotice.terminal, isOn: Binding(
                get: { terminal }, set: { selection.chooseAgentTools(offer, web: web, terminal: $0) }
            ))
            .disabled(!compatible && !terminal)
            .accessibilityIdentifier("chat-agent-terminal")
            Text(verbatim: ToolNotice.shell)
                .desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                .fixedSize(horizontal: false, vertical: true)
            if terminal {
                Text(verbatim: ToolNotice.offline).desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            }
            if !compatible {
                Text(verbatim: ChatAgentToolReview.incompatible)
                    .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
            } else if web || terminal {
                Text(verbatim: ccText("You'll review these permissions when you send. They expire after this reply.",
                                      "发送时还需确认。本次回复结束后，授权即失效。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            DesktopSectionHeader(ccText("Tools for this message", "本条消息可用的工具"))
        }
    }
}

struct ChatAgentToolReviewSheet: View {
    let review: ChatAgentToolReview
    let current: Bool
    let decide: (Bool) -> Void

    private var stop: String {
        if case .browse = review.scope { return ChatBrowseReview.stop }
        return ToolNotice.stop
    }

    private var message: some View {
        Text(verbatim: review.original.trimmed).desktopContentFont()
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .padding(8)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("chat-agent-tool-message")
    }

    @ViewBuilder private var question: some View {
        let text = review.original.trimmed
        Text(verbatim: ccText("Message", "本条消息")).desktopUIFont(.callout, weight: .semibold)
        if text.count > 140 || text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count > 3 {
            Text(verbatim: String(text.prefix(140)).replacingOccurrences(of: "\n", with: " ") + "…")
                .desktopContentFont().lineLimit(3)
            DisclosureGroup(ccText("View full message", "查看完整消息")) { message }
        } else { message }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: ccText("Allow for this message", "本次允许") + " · " + review.label)
                .desktopUIFont(.headline).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: ccText("This Mac", "这台 Mac") + " · " + review.host + " · " + review.offer.account)
                    Text(verbatim: review.recipient)
                    switch review.scope {
                    case .browse(_, let ranges):
                        if current {
                            question
                            ChatBrowseReview(ranges: ranges, destination: review.target.chatID,
                                             reviewer: review.browseReviewer)
                        }
                    case .tools(let tools):
                        Text(verbatim: ToolNotice.results(terminal: tools.terminal, cloud: !review.target.route.kind.isLocal))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        if tools.web {
                            Text(verbatim: ToolNotice.search(tools.offer)).desktopUIFont(.callout)
                        }
                        if tools.terminal {
                            Text(verbatim: ToolNotice.shell).desktopUIFont(.callout, weight: .medium)
                                .foregroundStyle(DesktopWarning())
                            Text(verbatim: ToolNotice.offline).desktopUIFont(.callout)
                        }
                        if tools.web && tools.terminal {
                            Text(verbatim: ToolNotice.both).desktopUIFont(.callout)
                        }
                        Text(verbatim: ToolNotice.budget)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        Text(verbatim: ccText("Message", "本条消息")).desktopUIFont(.callout, weight: .semibold)
                        message
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: current ? stop : ChatAgentToolReview.changed)
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                .fixedSize(horizontal: false, vertical: true)
            SettingsActions(alignment: .trailing) {
                Button(ccText("Back to edit", "返回编辑")) { decide(false) }
                    .keyboardShortcut(.cancelAction).buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("chat-agent-tool-cancel")
                Button(ccText("Allow once and send", "仅本次允许并发送")) { if current { decide(true) } }
                    .disabled(!current)
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("chat-agent-tool-confirm")
            }
        }
        .desktopUIFont(.body)
        .padding(16).managementSheetSize().privacySensitive()
    }
}

extension RunSummary {
    var agentToolNotice: String? {
        if chatBrowse == true { return ChatBrowseReview.stop }
        guard agentWeb == true || agentTerminal == true else { return nil }
        return ToolNotice.label(web: agentWeb == true, terminal: agentTerminal == true) + " · " + ToolNotice.stop
    }
}
