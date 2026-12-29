import AidesCore
import SwiftUI

struct HomeResearchSubagentChoice: View {
    let workspace: Workspace
    let draft: HomeResearchDraft
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if draft.subagentsAvailable(in: workspace) {
                Toggle(L10n.text("Allow read-only subtasks this time"), isOn: Binding(
                    get: { draft.subagents == .v1 },
                    set: { draft.setSubagents($0, in: workspace) }))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-subagents")
                    .focused($focused)
                    .task(id: draft.delegationConflict) {
                        guard draft.delegationConflict, let warning = draft.failure else { return }
                        focused = true
                        AccessibilityNotification.Announcement(warning).post()
                    }
                Text(L10n.text("Off uses 1 request. With this on, the total is 2 requests if the model works alone, or up to 4 if it splits the work. The same subscription model sees the full question at every step. It first sees source numbers, then one message per subtask. The final comparison uses both."))
                    .desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.text("Each request may count toward your plan’s usage limit."))
                    .desktopUIFont(.caption, weight: .medium)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-usage")
            } else {
                Text(L10n.text("This host doesn’t support research subtasks. Direct comparison uses 1 request."))
                    .desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-subagents-unavailable")
            }
        }
    }
}

extension HomeResearchSummary {
    /// An ordinary task can expose different tools, sources and follow-up rounds.
    /// In Home, only show checks bound to the two originals in this reviewed turn.
    func checks(_ event: TaskProgress, task: RunSummary, workspace: UUID?) -> [SubagentProgress]? {
        guard subagents == .v1, reference.workspaceID == workspace, task.id == id, task.chatID == chatID,
              task.status == status, task.inputMessageID == inputMessageID,
              event.belongs(to: task, workspace: workspace, origin: inputMessageID),
              let items = event.validatedSubagents(for: task), items.count <= HomeSubagentConsent.v1.maximumChildren,
              items.allSatisfy({ !$0.local && $0.round == 1 && $0.source == .document }),
              Set(items.compactMap(\.sourceOrdinal)) == [1, 2] else { return nil }
        return items
    }
}

struct HomeResearchProgress: View {
    let workspace: Workspace
    let summary: HomeResearchSummary
    @ViewState private var archive: TaskProgress?

    var body: some View {
        let session = ChatSession(workspace)
        let current = workspace.taskProgress?[summary.id]
        let restore = !workspace.isPreview && current == nil && summary.status.isTerminal &&
            workspace.replyOrigins?[summary.id] == summary.inputMessageID
        VStack(alignment: .leading, spacing: 6) {
            if let count = summary.requestsSent, (0...(HomeSubagentConsent.v1.additionalRequests + 1)).contains(count) {
                Text(count == 1 ? L10n.text("1 request sent") : L10n.text("\(count) requests sent"))
                    .desktopUIFont(.callout).accessibilityIdentifier("home-research-requests")
            }
            if let event = current ?? (restore ? archive : nil),
               let task = workspace.state.tasks.first(where: { $0.id == summary.id }),
               let agents = summary.checks(event, task: task, workspace: workspace.currentWorkspaceID) {
                let pending = workspace.subagentStops.filter { $0.isCurrent(in: event) }
                HomeResearchChecks(agents: agents, running: summary.status == .running,
                                   stopping: Set(pending.map(\.childID))) { agent in
                    guard let session else { return }
                    Task { await workspace.cancelSubagent(agent, displayed: event, session: session) }
                }
                .disabled(session == nil || workspace.isWorking || current == nil)
            }
        }
        .task(id: restore ? session : nil) {
            archive = nil
            guard restore, let session,
                  let page = try? await workspace.replySteps(for: summary.id, origin: summary.inputMessageID, after: 0),
                  !Task.isCancelled, ChatSession(workspace) == session else { return }
            archive = page.summary
        }
        .id(summary.id)
    }
}

struct HomeResearchChecks: View {
    let agents: [SubagentProgress]
    let running: Bool
    var stopping: Set<UUID> = []
    let stop: (SubagentProgress) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if running && agents.allSatisfy(\.isFinished) {
                Text(L10n.text("Generating the comparison…"))
                    .desktopUIFont(.callout, weight: .medium)
                    .accessibilityIdentifier("home-research-generating")
            }
            if running && agents.contains(where: { $0.stage == .cancelled }) {
                Text(L10n.text("The comparison still uses both original messages."))
                    .desktopUIFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("home-research-both-originals")
            }
            ChatSubagentProgress(agents: agents, stopping: stopping, originalMessages: true,
                                 cancel: running ? stop : nil)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
