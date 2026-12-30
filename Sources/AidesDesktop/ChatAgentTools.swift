import AidesCore
import Foundation

extension RunSummary {
    var agentToolNotice: String? {
        if chatBrowse == true {
            return ccText("Stop the reply to end history access. Already sent text cannot be recalled.",
                          "停止回复即可终止本次聊天记录访问。已发送的内容无法撤回。")
        }
        let label: String
        switch (agentWeb == true, agentTerminal == true) {
        case (true, true): label = ccText("Web and full terminal access", "网页与完整终端权限")
        case (true, false): label = ccText("Web search and browsing", "网页搜索与浏览")
        case (false, true): label = ccText("Full terminal access", "完整终端权限")
        case (false, false): return nil
        }
        return label + " · " + ccText("Stop the reply to end tool access. This cannot undo changes or recall data already sent.",
                                     "停止回复即可终止本次工具权限。已执行的更改和已发送的数据无法撤回。")
    }
}

extension ChatTurnTarget {
    /// A remotely paired Mac can be on loopback (e.g. a tunnel). Check both
    /// the pairing mode and the authenticated lease, including the local user.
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

extension TurnSelection {
    /// Restored legacy grants must be removed, never converted to a default-tool turn.
    var stagesHostTools: Bool { agentTools != nil || chatBrowse != nil }

    static var retiredToolsNotice: String {
        ccText("Draft kept. Its old tool permissions can’t be reused.",
               "草稿已保留。旧工具授权无法沿用。")
    }
}
