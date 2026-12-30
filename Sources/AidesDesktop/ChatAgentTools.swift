import AidesCore
import SwiftUI

extension ChatTurnTarget {
    /// A remotely paired Mac can be on loopback (e.g. a tunnel). Check both
    /// the pairing mode and the authenticated lease, including the local user.
    @MainActor func verifiedAgentTools(in workspace: Workspace, options: ContextOptions) -> AgentToolOffer? {
        guard let offer = options.agentTools, verifiesAgentToolOffer(offer, in: workspace) else { return nil }
        return offer
    }

    @MainActor func verifiesAgentToolOffer(_ offer: AgentToolOffer, in workspace: Workspace) -> Bool {
        guard offer.version == AgentToolOffer.currentVersion,
              workspace.state.inputPolicyVersion == AppState.currentInputPolicy, !workspace.isPreview,
              workspace.isLocalMode, session == ChatSession(workspace),
              let client = try? workspace.authenticated(), client.endpoint.isLoopback,
              client.credential?.deviceID == offer.host, offer.host == session.device,
              offer.workspace == workspaceID, workspace.currentWorkspaceID == workspaceID,
              offer.account == NSUserName(), !offer.account.isEmpty, !offer.searchProvider.trimmed.isEmpty,
              route.available(in: workspace.state), route.kind.isLocal
                ? route.kind == .mlx && route.connectionID == nil && route.credentialRevision == nil
                : route.method?.kind == route.kind && route.connectionID != nil && route.credentialRevision != nil
        else { return false }
        return true
    }
}

extension AgentToolGrant {
    // Only an explicit host offer of v2 can raise this turn's terminal budget.
    // A web-only choice always retains the original tool wire format.
    static func desktopTerminalVersion(enabled: Bool, advertised: Int?) -> Int? {
        enabled && advertised == 2 ? 2 : nil
    }

    func matchesTerminalOffer(_ options: ContextOptions) -> Bool {
        terminalVersion == Self.desktopTerminalVersion(enabled: terminal, advertised: options.agentTerminalVersion)
    }
}

extension TurnSelection {
    func validHostToolScope(for target: ChatTurnTarget, in state: AppState) -> Bool {
        guard state.inputPolicyVersion == AppState.currentInputPolicy else { return false }
        if let chatBrowse {
            return chatBrowse.offer.version == AgentToolOffer.currentVersion &&
                agentTools == nil && permitsChatBrowse && target.reviewedChats(chatBrowse, in: state) != nil
        }
        return agentTools?.offer.version == AgentToolOffer.currentVersion && permitsAgentTools
    }

    @MainActor func approvedHostOffer(for target: ChatTurnTarget, in workspace: Workspace,
                                      options: ContextOptions) -> AgentToolOffer? {
        if let grant = chatBrowse {
            guard agentTools == nil, permitsChatBrowse, grant.reviewer == workspace.state.settings.reviewModelID,
                  grant.offer == target.verifiedChatBrowse(in: workspace, options: options) else { return nil }
            return grant.offer
        }
        guard let grant = agentTools, permitsAgentTools, grant.matchesTerminalOffer(options),
              grant.offer == target.verifiedAgentTools(in: workspace, options: options) else { return nil }
        return grant.offer
    }

    mutating func chooseAgentTools(_ offer: AgentToolOffer, web: Bool, terminal: Bool,
                                   advertisedTerminalVersion: Int? = nil) {
        guard chatBrowse == nil else { return }
        guard web || terminal else { agentTools = nil; return }
        guard offer.version == AgentToolOffer.currentVersion else { return }
        var next = self
        if let version = AgentToolGrant.desktopTerminalVersion(enabled: terminal, advertised: advertisedTerminalVersion) {
            next.agentTools = AgentToolGrant(offer: offer, web: web, terminal: terminal, terminalVersion: version)
        } else {
            next.agentTools = AgentToolGrant(offer: offer, web: web, terminal: terminal)
        }
        if next.permitsAgentTools { self = next }
    }
}

/// The text stays in the local sheet. The stored draft selection is only a
/// choice of tools. A separate explicit approval is needed for each attempt.
struct ChatAgentToolReview: Identifiable {
    let id = UUID()
    let original: String
    let approval: ChatSubmissionApproval
    enum Scope {
        case tools(AgentToolGrant)
        case browse(ChatBrowseGrant, [ChatBrowseRange])
    }

    let scope: Scope
    let browseReviewer: ChatBrowseReviewer?
    let offer: AgentToolOffer
    var label: String {
        switch scope {
        case .tools(let grant): grant.desktopLabel
        case .browse(let grant, _): grant.desktopLabel
        }
    }
    let host: String
    let recipient: String
    let target: ChatTurnTarget
    let baseline: ChatReviewBaseline

    static var changed: String {
        ccText("Draft kept. Review the host, tools, model and message before sending again.",
               "草稿已保留。请重新核对主机、工具、模型和消息后再发送。")
    }

    static var unsupported: String {
        ccText("Draft kept. Update this Mac’s workspace host or turn off tools for this message.",
               "草稿已保留。请更新这台 Mac 的工作区主机，或关闭本条消息的工具。")
    }

    static var incompatible: String {
        ccText("Use tools separately from attachments, selected sources, device targets, project checks, pending permission changes and subtasks.",
               "请将工具与附件、所选来源、目标设备、项目检查、待保存的权限更改和子任务分开使用。")
    }

    @MainActor init?(original: String, approval: ChatSubmissionApproval, target: ChatTurnTarget,
                     workspace: Workspace, options: ContextOptions, attached: Bool) {
        guard !original.trimmed.isEmpty, approval.agentTools == nil, approval.shared == nil,
              approval.draft == nil, approval.comparison == nil, approval.whole == nil,
              let selection = workspace.turnSelections[target.chatID],
              target.accepts(selection, in: options),
              let offer = selection.approvedHostOffer(for: target, in: workspace, options: options),
              workspace.canUseMessageOnly(in: target.chatID, attached: attached),
              let profile = workspace.state.chatModels.first(where: { $0.id == target.route.modelID }) else { return nil }
        self.original = original
        self.approval = approval
        if let grant = selection.chatBrowse, let ranges = target.reviewedChats(grant, in: workspace.state) {
            let reviewer = ChatBrowseReviewer(in: workspace.state)
            guard reviewer?.id == workspace.state.settings.reviewModelID else { return nil }
            browseReviewer = reviewer
            scope = .browse(grant, ranges)
        } else if let tools = selection.agentTools, selection.chatBrowse == nil {
            browseReviewer = nil
            scope = .tools(tools)
        } else { return nil }
        self.offer = offer
        self.host = workspace.deviceName
        self.recipient = workspace.modelDestination(profile) + " · " + profile.localPickerName
        self.target = target
        self.baseline = ChatReviewBaseline(selection)
    }
}

/// Copies (including the new-chat path) share one consumable confirmation.
/// Never encoded, stored in pendingSends or restored by a retry.
final class ChatAgentToolApproval: Equatable, Sendable {
    private let original, message: Data
    private let version: UUID?
    private let recipient: String
    private let browseReviewer: ChatBrowseReviewer?
    private let baseline: ChatReviewBaseline
    private let target: ChatTurnTarget
    @MainActor private final class Usage { var unused = true }
    private let usage: Usage

    static func == (lhs: ChatAgentToolApproval, rhs: ChatAgentToolApproval) -> Bool { lhs === rhs }

    @MainActor init(_ review: ChatAgentToolReview) {
        usage = Usage()
        original = ChatComparisonReview.digest(review.original)
        message = ChatComparisonReview.digest(review.original.trimmed)
        version = review.approval.version
        recipient = review.recipient
        browseReviewer = review.browseReviewer
        baseline = review.baseline
        target = review.target
    }

    func matches(_ approval: ChatSubmissionApproval, original text: String) -> Bool {
        approval.draft == nil && approval.version == version && approval.comparison == nil &&
            approval.shared == nil && approval.whole == nil && original == ChatComparisonReview.digest(text)
    }

    @MainActor func take(_ approval: ChatSubmissionApproval) -> Bool {
        guard usage.unused else { return false }
        usage.unused = false
        return approval.draft == nil && approval.version == version && approval.comparison == nil &&
            approval.shared == nil && approval.whole == nil
    }

    @MainActor func permits(_ text: String, in workspace: Workspace, chat: UUID, source: UUID,
                            route: ChatModelRoute, selection: TurnSelection?, attached: Bool) -> Bool {
        guard source == chat, target.chatID == chat, message == ChatComparisonReview.digest(text),
              target.route == route, workspace.chatRoutesSeen[source] == route,
              target.session == ChatSession(workspace), workspace.isLocalMode, !workspace.isPreview,
              let client = try? workspace.authenticated(), client.endpoint.isLoopback,
              let current = workspace.state.chats.first(where: { $0.id == chat }), current.archivedAt == nil,
              current.role == .task, current.modelID == route.modelID || (current.modelID == nil && current.messages.isEmpty),
              current.approval?.version == version, workspace.draftApprovals[source] == nil,
              let model = workspace.state.chatModels.first(where: { $0.id == route.modelID }),
              target.sameReview(as: ChatTurnTarget(workspace, chat: current, model: model)),
              recipient == workspace.modelDestination(model) + " · " + model.localPickerName,
              workspace.canUseMessageOnly(in: source, attached: attached),
              let selection, selection.validHostToolScope(for: target, in: workspace.state),
              selection.chatBrowse == nil || ChatBrowseReviewer.unchanged(browseReviewer, in: workspace.state),
              baseline.matches(selection), baseline.matches(workspace.turnSelections[source]) else { return false }
        return true
    }

    @MainActor func proof(for text: String, workspace: Workspace, chat: Chat, source: UUID,
                          route: ChatModelRoute, selection: TurnSelection) async throws -> String {
        let changed = ServerError.response(status: 409, message: ChatAgentToolReview.changed)
        func current() -> Bool {
            permits(text, in: workspace, chat: chat.id, source: source, route: route,
                    selection: selection, attached: false)
        }
        guard current() else { throw changed }
        let options: ContextOptions = try await workspace.authenticated().post(
            ["context", "options"], body: OptionsRequest(chat, locale: ccText("en", "zh-Hans")))
        try Task.checkCancellation()
        guard current(), target.accepts(selection, in: options),
              let offer = selection.approvedHostOffer(for: target, in: workspace, options: options) else { throw changed }
        let proof = try await LocalService.run("desktop-proof", arguments: [offer.workspace.uuidString, offer.host.uuidString])
        try Task.checkCancellation()
        guard current(), selection.approvedHostOffer(for: target, in: workspace, options: options) == offer,
              proof.utf8.count == 64, proof.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw changed }
        return proof
    }
}
