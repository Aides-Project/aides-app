import AidesCore
import SwiftUI

/// Commands in the pinned chat's existing menu. Opening a record never
/// appends it to the chat or changes the model selected for the conversation.
struct AideActions: View {
    let workspace: Workspace
    let reading: HomeAgentReading
    let settings: () -> Void

    private var current: HomeAgentSnapshot? {
        guard workspace.isConnected, workspace.connectionError == nil,
              !workspace.home.isRechecking, !workspace.home.loadFailed,
              let snapshot = workspace.home.snapshot, snapshot.settings.enabled,
              snapshot.workspaceID == workspace.currentWorkspaceID else { return nil }
        return snapshot
    }

    var body: some View {
        let lease = WorkspaceRouteLease(workspace)
        if let snapshot = current {
            if snapshot.research != nil {
                HomeResearchButton(workspace: workspace, draft: reading.research)
            }
            if !snapshot.taskListChoices.isEmpty {
                Button(L10n.text("View tasks by status")) {
                    present(lease) { !$0.taskListChoices.isEmpty }
                }
                .accessibilityIdentifier("aide-tasks")
            }
            records(snapshot, lease: lease)
            Button(L10n.text("Manage reminders")) {
                present(lease, section: .management) { _ in true }
            }
            .accessibilityIdentifier("home-agent-manage")
        }
        Button(L10n.text("Home services")) {
            guard WorkspaceRouteLease(workspace) == lease else { return }
            settings()
        }
        .accessibilityIdentifier("home-agent-settings")
    }

    /// A previous device may already have history or approvals. Reading them
    /// must not depend on signing up for a model or finishing setup.
    @ViewBuilder var setupMenu: some View {
        if let snapshot = current, !snapshot.conversations.isEmpty || snapshot.items.contains(where: \.isPendingApproval) {
            let lease = WorkspaceRouteLease(workspace)
            let title = setupTitle(snapshot)
            DesktopActionMenu(iconOnly: true) {
                records(snapshot, lease: lease)
            } label: {
                Label(title, systemImage: "ellipsis.circle")
            }
            .accessibilityIdentifier("aide-setup-records")
            .accessibilityLabel(title)
            .help(title)
        }
    }

    private func setupTitle(_ snapshot: HomeAgentSnapshot) -> String {
        var labels: [String] = []
        if snapshot.items.contains(where: \.isPendingApproval) { labels.append(L10n.text("Pending approvals")) }
        if !snapshot.conversations.isEmpty { labels.append(L10n.text("Home conversations")) }
        return labels.formatted(.list(type: .and).locale(L10n.locale))
    }

    @ViewBuilder
    private func records(_ snapshot: HomeAgentSnapshot, lease: WorkspaceRouteLease) -> some View {
        if snapshot.items.contains(where: \.isPendingApproval) {
            Button(L10n.text("Pending approvals")) {
                present(lease, section: .approvals) { $0.items.contains(where: \.isPendingApproval) }
            }
            .accessibilityIdentifier("aide-approvals")
        }
        if !snapshot.conversations.isEmpty {
            Button(L10n.text("Home conversations")) {
                present(lease, section: .history) { !$0.conversations.isEmpty }
            }
            .accessibilityIdentifier("home-agent-history")
        }
    }

    private func present(_ lease: WorkspaceRouteLease, section: HomeAgentReading.Section = .tasks,
                         offered: (HomeAgentSnapshot) -> Bool) {
        guard WorkspaceRouteLease(workspace) == lease, !reading.presented, !reading.research.presented,
              let snapshot = current, offered(snapshot) else { return }
        reading.overview()
        reading.section = section
        reading.presented = true
    }
}

extension HomeAgentItem {
    var isPendingApproval: Bool {
        (kind == .approval || kind == .meeting) && (expiresAt ?? .distantFuture) > .now
    }
}
