import AidesCore
import SwiftUI

extension RunSummary {
    /// Older hosts only asked for step review on combined web and terminal runs.
    /// An explicit false stops polling even if both legacy flags are still set.
    var shouldMonitorAgentActions: Bool {
        status == .running && (agentActionReview ?? (agentWeb == true && agentTerminal == true))
    }
}

/// Poll only the active conversation on a paired Mac. Progress metadata
/// enables polling but cannot supply an action or approve one.
private struct ActionReviewTarget: Equatable {
    let task: UUID
    let input: UUID
    let attempt: UUID
    let host: UUID
    let turn: ChatTurnTarget
    let recipient: String

    @MainActor init?(_ workspace: Workspace, chatID: UUID) {
        guard let run = ChatFollowUpTarget.active(in: chatID, state: workspace.state),
              run.shouldMonitorAgentActions,
              let input = run.inputMessageID, let model = run.modelID, let attempt = run.followUpAttemptID,
              let host = workspace.verifiedAgentHost,
              let chat = workspace.state.chats.first(where: { $0.id == chatID }),
              chat.role == .task, chat.archivedAt == nil, chat.modelID == model,
              chat.messages.contains(where: { $0.id == input && $0.role == .user }),
              let profile = workspace.state.chatModels.first(where: { $0.id == model }),
              let turn = ChatTurnTarget(workspace, chat: chat, model: profile) else { return nil }
        task = run.id
        self.input = input
        self.attempt = attempt
        self.host = host
        self.turn = turn
        let name = profile.localPickerName
        let modelLabel = name == turn.route.model ? name : "\(name) (\(turn.route.model))"
        if let connection = workspace.state.cloudConnection(for: profile) {
            let service = connection.method.chatBillingLabel(in: DesktopLocalization.shared.language)
            recipient = [service, connection.account?.trimmed, modelLabel]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        } else {
            guard turn.route.kind == .mlx else { return nil }
            recipient = ccText("MLX on the execution host", "执行主机上的 MLX") + "\n" + modelLabel
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task == rhs.task && lhs.input == rhs.input && lhs.attempt == rhs.attempt && lhs.host == rhs.host &&
            lhs.recipient == rhs.recipient && lhs.turn.sameReview(as: rhs.turn)
    }
}

private struct ActionDecision: Encodable, Sendable {
    let id: UUID
    let allow: Bool
    let proof: String
}

extension AgentActionPrompt {
    // Swift String equality alone equates canonically equivalent byte sequences.
    func matchesReview(_ other: AgentActionPrompt?) -> Bool {
        guard let other else { return false }
        return self == other && value.utf8.elementsEqual(other.value.utf8) &&
            offer.account.utf8.elementsEqual(other.offer.account.utf8) &&
            offer.searchProvider.utf8.elementsEqual(other.offer.searchProvider.utf8)
    }

    struct TerminalWindow: Decodable {
        let columns, rows: Int
        let command, directory: String?
    }

    var terminalWindow: TerminalWindow? {
        guard action == "terminal_start_in" || action == "terminal_resize",
              let window = try? JSONDecoder().decode(TerminalWindow.self, from: Data(value.utf8)),
              (1...1000).contains(window.columns), (1...1000).contains(window.rows) else { return nil }
        if action == "terminal_start_in" {
            guard window.directory?.hasPrefix("/") == true, window.command?.isEmpty == false else { return nil }
        } else if window.command != nil || window.directory != nil { return nil }
        return window
    }

    var reviewableAction: Bool {
        guard !value.isEmpty else { return false }
        switch action {
        case "search_web", "terminal_start": return offset == nil && session == nil
        case "open_url": return (offset ?? 0) >= 0 && session == nil
        case "terminal_start_in": return offset == nil && session == nil && terminalWindow != nil
        case "terminal_write", "terminal_resize", "terminal_stop":
            guard action != "terminal_resize" || terminalWindow != nil else { return false }
            guard let session, session.wholeMatch(of: /T[1-9][0-9]*/) != nil else { return false }
            return offset == nil && (action != "terminal_stop" || value == session)
        default: return false
        }
    }

    /// Display a separate literal representation. In particular a typed "\n"
    /// must be distinguishable from a newline delivered to an interactive shell.
    var visibleActionValue: String {
        var text = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 9: text += "\\t"
            case 10: text += "\\n"
            case 13: text += "\\r"
            case 92: text += "\\\\"
            default:
                let properties = scalar.properties
                if properties.isWhitespace || properties.isDefaultIgnorableCodePoint ||
                    properties.generalCategory == .format || properties.generalCategory == .control {
                    text += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                } else {
                    text.unicodeScalars.append(scalar)
                }
            }
        }
        return text
    }
}

@MainActor @Observable
private final class ActionReviewMonitor {
    let target: ActionReviewTarget
    private let workspace: Workspace
    private let client: ServerClient
    private var received: AgentActionPrompt?
    var pending: AgentActionPrompt? {
        guard let received, valid(received) else { return nil }
        return received
    }
    private var consumed = Set<UUID>()
    private var submitting = false
    private var active = true

    init?(workspace: Workspace, target: ActionReviewTarget) {
        guard let client = try? workspace.authenticated(),
              ActionReviewTarget(workspace, chatID: target.turn.chatID) == target else { return nil }
        self.workspace = workspace
        self.client = client
        self.target = target
    }

    private var route: [String] { ["tasks", target.task.uuidString, "tool-review"] }

    private var current: Bool {
        active && ActionReviewTarget(workspace, chatID: target.turn.chatID) == target
    }

    private func valid(_ prompt: AgentActionPrompt) -> Bool {
        guard let requester = prompt.requester, prompt.attempt == target.attempt,
              prompt.task == target.task, prompt.modelID == target.turn.route.modelID,
              workspace.state.devices.contains(where: { $0.id == requester }) else { return false }
        return current && prompt.reviewableAction && target.turn.verifiesAgentToolOffer(prompt.offer, in: workspace)
    }

    func discard() {
        active = false
        received = nil
    }

    func watch() async {
        defer { discard() }
        while current, !Task.isCancelled {
            if !submitting {
                let before = consumed.count
                do {
                    let state: AgentActionReviewState = try await client.get(route)
                    guard current, !Task.isCancelled else { return }
                    // A late GET must never revive the question just answered.
                    if before == consumed.count {
                        if let next = state.pending, !consumed.contains(next.id) {
                            guard valid(next), received?.id != next.id || next.matchesReview(received) else { return }
                            if received != next { received = next }
                        } else {
                            received = nil
                        }
                    }
                } catch {
                    received = nil
                    if case ServerError.response(let code, _) = error, (400...499).contains(code) { return }
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func decide(_ shown: AgentActionPrompt, allow: Bool) {
        guard !submitting, shown.matchesReview(pending),
              consumed.insert(shown.id).inserted else { return }
        received = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
                // Obtain a fresh ticket on the reviewer's authenticated lease.
                // A local host-registration proof must never authorize a step.
                guard valid(shown), !Task.isCancelled else { return }
                let live: AgentActionReviewState = try await client.get(route)
                guard shown.matchesReview(live.pending), valid(shown), !Task.isCancelled else { return }
                guard let proof = live.proof, proof.utf8.count == 64,
                      proof.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw ServerError.invalidResponse }
                let answer = ActionDecision(id: shown.id, allow: allow, proof: proof)
                let _: AgentActionReviewState = try await client.post(route, body: answer)
            } catch {
                guard current, workspace.error == nil else { return }
                workspace.error = ccText("Couldn’t confirm your decision. Check the task before continuing.",
                                         "无法确认本步决定是否已送达。请先查看任务状态。")
            }
        }
    }

    func stop(_ shown: AgentActionPrompt) {
        guard shown.matchesReview(pending), !workspace.isWorking else { return }
        discard()
        Task {
            guard ActionReviewTarget(workspace, chatID: target.turn.chatID) == target else { return }
            await workspace.cancel(target.task)
        }
    }
}

struct AgentActionReview: ViewModifier {
    let workspace: Workspace
    let chatID: UUID
    @ViewState private var monitor: ActionReviewMonitor?
    @ViewState private var presenter = WorkspacePresentation()

    func body(content: Content) -> some View {
        let target = ActionReviewTarget(workspace, chatID: chatID)
        let live = monitor?.target == target ? monitor : nil
        let shown = live?.pending
        content
            .background { WorkspaceWindowAnchor(owner: presenter).allowsHitTesting(false).accessibilityHidden(true) }
            .task(id: target) {
                monitor?.discard()
                monitor = nil
                guard !Task.isCancelled, let target,
                      let next = ActionReviewMonitor(workspace: workspace, target: target) else { return }
                monitor = next
                await next.watch()
            }
            .onDisappear { monitor?.discard() }
            // Unmounting this chat or revoking another device must not deny
            // a request that is still being reviewed on a different Mac.
            .sheet(item: .constant(shown)) { prompt in
                if let live, let requester = prompt.requester, prompt.matchesReview(live.pending) {
                    ActionReviewSheet(prompt: prompt, requester: workspace.deviceLabel(requester, includeHost: false),
                                      host: workspace.deviceLabel(prompt.offer.host, includeHost: false),
                                      recipient: live.target.recipient, canStop: !workspace.isWorking,
                                      decide: { live.decide(prompt, allow: $0) },
                                      stop: { live.stop(prompt) })
                        .reviewSheetSize(width: 640, height: 570, presenter: presenter)
                        .interactiveDismissDisabled()
                }
            }
    }
}

private struct ActionReviewSheet: View {
    let prompt: AgentActionPrompt
    let requester: String
    let host: String
    let recipient: String
    let canStop: Bool
    let decide: (Bool) -> Void
    let stop: () -> Void

    private var title: String {
        switch prompt.action {
        case "search_web": ccText("Review web search", "核对网页搜索")
        case "open_url": ccText("Review website request", "核对网页访问")
        case "terminal_start_in": ccText("Review command and working directory", "核对终端命令和工作目录")
        case "terminal_resize": ccText("Review terminal window size", "核对终端窗口大小")
        case "terminal_write": ccText("Review terminal input", "核对终端输入")
        case "terminal_stop": ccText("Review stopping a terminal session", "核对停止终端会话")
        default: ccText("Review terminal command", "核对终端命令")
        }
    }

    private var risk: String {
        switch prompt.action {
        case "terminal_stop":
            ccText("Stopping the session ends running commands. It won’t undo earlier changes.",
                   "停止会话将终止其中运行的命令，不会撤销已执行的更改。")
        case "terminal_resize":
            ccText("Resizing notifies the running program and may change how it behaves.",
                   "调整窗口大小会通知正在运行的程序，可能改变其行为。")
        case "search_web":
            ccText("The search service will receive the full query. Check for private data from the terminal.",
                   "搜索服务会收到完整搜索词。请检查其中是否含有来自终端的私人资料。")
        case "open_url":
            ccText("The site may receive private terminal data in the URL. Check the domain, path and parameters.",
                   "网址可能把终端中的私人资料发给目标网站。请核对域名、路径和参数。")
        default:
            ccText("Web content can mislead the model. Commands can access files and the network. Stopping won’t undo earlier actions.",
                   "网页内容可能误导模型。命令可读写文件和联网，停止任务不会撤销已执行的操作。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader).padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ReviewField(title: ccText("Requested from", "发起设备"), value: requester)
                    ReviewField(title: ccText("Execution host", "执行主机"), value: host)
                    ReviewField(title: ccText("Host account", "主机账户"), value: prompt.offer.account)
                    ReviewField(title: ccText("Receiving model", "接收结果的模型"), value: recipient)
                    if prompt.action == "search_web" {
                        ReviewField(title: ccText("Search service", "搜索服务"), value: prompt.offer.searchProvider)
                    } else if prompt.action == "open_url",
                              let domain = URL(string: prompt.value)?.host(percentEncoded: true) {
                        ReviewField(title: ccText("Website", "目标网站"), value: domain)
                    } else if prompt.action == "terminal_start" {
                        ReviewField(title: ccText("Working directory", "工作目录"),
                                    value: ccText("Home folder of the host account", "执行主机上该账户的个人文件夹"))
                    }
                    if let session = prompt.session {
                        ReviewField(title: ccText("Terminal session", "终端会话"), value: session)
                    }
                    if let window = prompt.terminalWindow {
                        if let directory = window.directory {
                            literal(ccText("Working directory", "工作目录"), value: directory)
                        }
                        if let command = window.command {
                            literal(ccText("Command", "命令"), value: command)
                        }
                        ReviewField(title: ccText("Terminal window", "终端窗口"),
                            value: ccText("\(window.columns) columns × \(window.rows) rows",
                                          "\(window.columns) 列 × \(window.rows) 行"))
                    }
                    if let offset = prompt.offset {
                        ReviewField(title: ccText("UTF-8 byte offset", "UTF-8 字节偏移量"), value: String(offset))
                    }
                    Divider()
                    literal(ccText("Full request", "本步请求全文"), value: prompt.value)
                    let escaped = prompt.visibleActionValue
                    if escaped != prompt.value {
                        literal(ccText("With spaces and control characters escaped", "空格和控制字符的转义对照"),
                                value: escaped)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: risk).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { stopButton; Spacer(); decisions }
                    VStack(alignment: .trailing) { stopButton; decisions }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }.padding(16)
        }
        .desktopUIFont(.body)
        .lineLimit(nil)
        .privacySensitive()
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .onExitCommand { decide(false) }
        .accessibilityIdentifier("chat-agent-action-review")
    }

    private func literal(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).desktopUIFont(.callout, weight: .medium).foregroundStyle(ReviewSecondary())
            Text(verbatim: value).desktopUIFont(.body, design: .monospaced)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var stopButton: some View {
        Button(ccText("Stop task", "停止任务"), role: .destructive, action: stop)
            .disabled(!canStop).accessibilityIdentifier("chat-agent-action-stop")
    }

    private var decisions: some View {
        HStack {
            Button(ccText("Decline this step", "拒绝本步"), role: .cancel) { decide(false) }
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("chat-agent-action-decline")
            Button(ccText("Allow this step only", "仅允许本步")) { decide(true) }
                .accessibilityIdentifier("chat-agent-action-allow")
        }
    }
}
