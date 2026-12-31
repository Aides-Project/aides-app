import AidesCore
import Foundation

extension RunSummary {
    var agentToolNotice: String? {
        if chatBrowse == true {
            return L10n.text("Stop the reply to end history access. Already sent text cannot be recalled.")
        }
        let label: String
        switch (agentWeb == true, agentTerminal == true) {
        case (true, true): label = L10n.text("Web and full terminal access")
        case (true, false): label = L10n.text("Web search and browsing")
        case (false, true): label = L10n.text("Full terminal access")
        case (false, false): return nil
        }
        return label + " · " + L10n.text("Stop the reply to end tool access. This cannot undo changes or recall data already sent.")
    }
}

extension Workspace {
    /// The host designation is registered separately from the device viewing
    /// the review. Wait for both snapshots, including after a reconnect.
    var verifiedAgentHost: UUID? {
        guard !isPreview, acceptsCurrentInput, currentWorkspaceID != nil,
              let client = try? authenticated(), client.requests != nil,
              let viewer = deviceID, client.credential?.deviceID == viewer,
              !isLocalMode || client.endpoint.isLoopback,
              let host = files.board.host,
              let executor = files.board.uniqueProfile(host), executor.verifiedHost == true, executor.version == 1,
              state.devices.contains(where: { $0.id == host }),
              state.devices.contains(where: { $0.id == viewer }) else { return nil }
        return host
    }
}

extension ChatTurnTarget {
    /// A paired endpoint can be on loopback. Its execution account belongs
    /// to the workspace host, even when the reviewer signs in as another user.
    @MainActor func verifiesAgentToolOffer(_ offer: AgentToolOffer, in workspace: Workspace) -> Bool {
        guard offer.version == AgentToolOffer.currentVersion,
              session == ChatSession(workspace), offer.host == workspace.verifiedAgentHost,
              offer.workspace == workspaceID, workspace.currentWorkspaceID == workspaceID,
              !offer.account.trimmed.isEmpty, !offer.searchProvider.trimmed.isEmpty,
              !workspace.isLocalMode || offer.host != session.device || offer.account.utf8.elementsEqual(NSUserName().utf8),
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
        L10n.text("Draft kept. Its old tool permissions can’t be reused.")
    }
}
