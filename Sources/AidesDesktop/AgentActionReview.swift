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
            recipient = L10n.text("MLX on the execution host") + "\n" + modelLabel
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

private extension AgentActionReviewState {
    var reviewProof: String? {
        guard let proof, proof.utf8.count == 64,
              proof.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return proof
    }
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
    private enum Phase { case waiting, showing, submitting }
    let target: ActionReviewTarget
    private let workspace: Workspace
    private let client: ServerClient
    // Keep the exact prompt across a lost GET, never the ticket or the user's decision.
    private var received: AgentActionPrompt?
    var pending: AgentActionPrompt? {
        guard phase == .showing, let received, valid(received) else { return nil }
        return received
    }
    private var consumed = Set<UUID>()
    private var phase = Phase.waiting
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

    private func retire(_ prompt: AgentActionPrompt) {
        consumed.insert(prompt.id)
        received = nil
    }

    private static func interrupted(_ error: Error) -> Bool {
        if case ServerError.response(let status, _) = error { return (500...599).contains(status) }
        guard let error = error as? URLError else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed].contains(error.code)
    }

    func watch() async {
        defer { discard() }
        while current, !Task.isCancelled {
            let before = phase
            if before != .submitting {
                do {
                    let state: AgentActionReviewState = try await client.get(route)
                    guard current, !Task.isCancelled else { return }
                    // Only this serial poll can enter .showing. A click leaves it even if
                    // the decision's own GET fails before this older poll comes back.
                    if phase == before {
                        if let next = state.pending, !consumed.contains(next.id) {
                            if let received, received.id != next.id { retire(received) }
                            guard valid(next), received == nil || next.matchesReview(received) else { return }
                            if received == nil { received = next }
                            phase = state.reviewProof == nil ? .waiting : .showing
                        } else {
                            phase = .waiting
                        }
                    }
                } catch {
                    if phase == before {
                        phase = .waiting
                        if case ServerError.response(let code, _) = error, (400...499).contains(code) { return }
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func decide(_ shown: AgentActionPrompt, allow: Bool) {
        guard shown.matchesReview(pending) else { return }
        phase = .submitting
        Task {
            defer { phase = .waiting }
            do {
                // Obtain a fresh ticket on the reviewer's authenticated lease.
                // A local host-registration proof must never authorize a step.
                guard valid(shown), !Task.isCancelled else { return }
                let live: AgentActionReviewState = try await client.get(route)
                // A changed/invalid reply or any attempted POST retires this presentation.
                retire(shown)
                guard shown.matchesReview(live.pending), valid(shown), !Task.isCancelled else { return }
                guard let proof = live.reviewProof else { throw ServerError.invalidResponse }
                let answer = ActionDecision(id: shown.id, allow: allow, proof: proof)
                let _: AgentActionReviewState = try await client.post(route, body: answer)
            } catch {
                if !Self.interrupted(error) { retire(shown) }
                guard current, workspace.error == nil else { return }
                workspace.error = L10n.text("Couldn’t confirm your decision. Check the task before continuing.")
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
        case "search_web": L10n.text("Review web search")
        case "open_url": L10n.text("Review website request")
        case "terminal_start_in": L10n.text("Review command and working directory")
        case "terminal_resize": L10n.text("Review terminal window size")
        case "terminal_write": L10n.text("Review terminal input")
        case "terminal_stop": L10n.text("Review stopping a terminal session")
        default: L10n.text("Review terminal command")
        }
    }

    private var risk: String {
        switch prompt.action {
        case "terminal_stop":
            L10n.text("Stopping the session ends running commands. It won’t undo earlier changes.")
        case "terminal_resize":
            L10n.text("Resizing notifies the running program and may change how it behaves.")
        case "search_web":
            L10n.text("The search service will receive the full query. Check for private data from the terminal.")
        case "open_url":
            L10n.text("The site may receive private terminal data in the URL. Check the domain, path and parameters.")
        default:
            L10n.text("Web content can mislead the model. Commands can access files and the network. Stopping won’t undo earlier actions.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).desktopUIFont(.title3, weight: .semibold)
                .accessibilityAddTraits(.isHeader).padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ReviewField(title: L10n.text("Requested from", id: "agentActionReview.requestedFrom"), value: requester)
                    ReviewField(title: L10n.text("Execution host"), value: host)
                    ReviewField(title: L10n.text("Host account"), value: prompt.offer.account)
                    ReviewField(title: L10n.text("Receiving model"), value: recipient)
                    if prompt.action == "search_web" {
                        ReviewField(title: L10n.text("Search service"), value: prompt.offer.searchProvider)
                    } else if prompt.action == "open_url",
                              let domain = URL(string: prompt.value)?.host(percentEncoded: true) {
                        ReviewField(title: L10n.text("Website", id: "agentActionReview.website"), value: domain)
                    } else if prompt.action == "terminal_start" {
                        ReviewField(title: L10n.text("Working directory"),
                                    value: L10n.text("Home folder of the host account"))
                    }
                    if let session = prompt.session {
                        ReviewField(title: L10n.text("Terminal session"), value: session)
                    }
                    if let window = prompt.terminalWindow {
                        if let directory = window.directory {
                            literal(L10n.text("Working directory"), value: directory)
                        }
                        if let command = window.command {
                            literal(L10n.text("Command"), value: command)
                        }
                        ReviewField(title: L10n.text("Terminal window"),
                            value: L10n.text("\(window.columns) columns × \(window.rows) rows"))
                    }
                    if let offset = prompt.offset {
                        ReviewField(title: L10n.text("UTF-8 byte offset"), value: String(offset))
                    }
                    Divider()
                    literal(L10n.text("Full request"), value: prompt.value)
                    let escaped = prompt.visibleActionValue
                    if escaped != prompt.value {
                        literal(L10n.text("With spaces and control characters escaped"),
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
        Button(L10n.text("Stop task"), role: .destructive, action: stop)
            .disabled(!canStop).accessibilityIdentifier("chat-agent-action-stop")
    }

    private var decisions: some View {
        HStack {
            Button(L10n.text("Decline this step"), role: .cancel) { decide(false) }
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("chat-agent-action-decline")
            Button(L10n.text("Allow this step only")) { decide(true) }
                .accessibilityIdentifier("chat-agent-action-allow")
        }
    }
}
