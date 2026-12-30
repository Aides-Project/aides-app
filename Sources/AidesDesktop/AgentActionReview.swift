import AidesCore
import SwiftUI

extension RunSummary {
    /// Older hosts only asked for step review on combined web and terminal runs.
    /// An explicit false stops polling even if both legacy flags are still set.
    var shouldMonitorAgentActions: Bool {
        status == .running && (agentActionReview ?? (agentWeb == true && agentTerminal == true))
    }
}

/// Poll only the active conversation on the owner's Mac. Progress metadata
/// enables polling but cannot supply an action or approve one.
private struct ActionReviewTarget: Equatable {
    let task: UUID
    let input: UUID
    let attempt: UUID?
    let turn: ChatTurnTarget
    let recipient: String

    @MainActor init?(_ workspace: Workspace, chatID: UUID) {
        guard let run = ChatFollowUpTarget.active(in: chatID, state: workspace.state),
              run.shouldMonitorAgentActions,
              let input = run.inputMessageID, let model = run.modelID,
              workspace.isLocalMode, !workspace.isPreview,
              let client = try? workspace.authenticated(), client.endpoint.isLoopback,
              let device = client.credential?.deviceID, device == workspace.deviceID,
              let chat = workspace.state.chats.first(where: { $0.id == chatID }),
              chat.role == .task, chat.archivedAt == nil, chat.modelID == model,
              let profile = workspace.state.chatModels.first(where: { $0.id == model }),
              let turn = ChatTurnTarget(workspace, chat: chat, model: profile),
              turn.workspaceID != nil, turn.session.device == device else { return nil }
        task = run.id
        self.input = input
        attempt = run.followUpAttemptID
        self.turn = turn
        recipient = workspace.modelDestination(profile) + " · " + profile.localPickerName
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task == rhs.task && lhs.input == rhs.input && lhs.attempt == rhs.attempt &&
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
        return self == other && value.utf8.elementsEqual(other.value.utf8)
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
        case "terminal_write", "terminal_resize":
            guard action != "terminal_resize" || terminalWindow != nil else { return false }
            guard let session, session.count > 1, session.first == "T" else { return false }
            return offset == nil && session.utf8.dropFirst().allSatisfy { (48...57).contains($0) }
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
    private(set) var pending: AgentActionPrompt?
    private var consumed = Set<UUID>()
    private var submitting = false
    private var active = true

    init?(workspace: Workspace, target: ActionReviewTarget) {
        guard let client = try? workspace.authenticated(), client.endpoint.isLoopback else { return nil }
        self.workspace = workspace
        self.client = client
        self.target = target
    }

    private var route: [String] { ["tasks", target.task.uuidString, "tool-review"] }

    private var current: Bool {
        active && ActionReviewTarget(workspace, chatID: target.turn.chatID) == target
    }

    private func valid(_ prompt: AgentActionPrompt) -> Bool {
        current && prompt.task == target.task && prompt.modelID == target.turn.route.modelID &&
            prompt.reviewableAction && target.turn.verifiesAgentToolOffer(prompt.offer, in: workspace)
    }

    func discard() {
        active = false
        pending = nil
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
                            guard valid(next), pending?.id != next.id || next.matchesReview(pending) else { return }
                            if pending != next { pending = next }
                        } else {
                            pending = nil
                        }
                    }
                } catch {
                    pending = nil
                    if case ServerError.response(let code, _) = error, (400...499).contains(code) { return }
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func decide(_ shown: AgentActionPrompt, allow: Bool) {
        guard !submitting, shown.matchesReview(pending), valid(shown),
              consumed.insert(shown.id).inserted else { return }
        pending = nil
        submitting = true
        Task {
            defer { submitting = false }
            do {
                let offer = shown.offer
                let proof = try await LocalService.run("desktop-proof",
                    arguments: [offer.workspace.uuidString, offer.host.uuidString])
                guard valid(shown), !Task.isCancelled else { return }
                guard proof.utf8.count == 64, proof.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
                else { throw ServerError.invalidResponse }
                let live: AgentActionReviewState = try await client.get(route)
                guard shown.matchesReview(live.pending), valid(shown), !Task.isCancelled else { return }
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
        guard shown.matchesReview(pending), current, !workspace.isWorking else { return }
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
            .sheet(item: Binding(get: { shown }, set: { value in
                if value == nil, let shown { live?.decide(shown, allow: false) }
            })) { prompt in
                if let live, prompt.matchesReview(live.pending) {
                    ActionReviewSheet(prompt: prompt, host: workspace.deviceName,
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
        default: ccText("Review terminal command", "核对终端命令")
        }
    }

    private var risk: String {
        switch prompt.action {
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
                    ReviewField(title: ccText("This Mac", "这台 Mac"), value: host)
                    ReviewField(title: ccText("Account", "账户"), value: prompt.offer.account)
                    ReviewField(title: ccText("Results go to", "结果接收方"), value: recipient)
                    if prompt.action == "search_web" {
                        ReviewField(title: ccText("Search service", "搜索服务"), value: prompt.offer.searchProvider)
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
