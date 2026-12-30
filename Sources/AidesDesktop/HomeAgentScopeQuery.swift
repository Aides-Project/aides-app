import AidesCore
import SwiftUI

extension HomeAgentSnapshot {
    var taskListChoices: [DesktopOption<WorkStatus>] {
        guard settings.enabled, scopeQueryVersion == 1 else { return [] }
        return [
            .init(.queued, L10n.text("View queued tasks")),
            .init(.completed, L10n.text("View completed tasks")),
            .init(.failed, L10n.text("View failed tasks"))
        ]
    }

    /// An offer belongs only to the current, visible result. A status label,
    /// count or reference on an older answer cannot be used as a cursor.
    func nextTaskPage(_ id: UUID) -> HomeScopeQuery? {
        guard settings.enabled, scopeQueryVersion == 1, let turn = nextScopeTurns?[id],
              let thread = conversations.first(where: { $0.id == id }),
              !thread.archived, thread.itemID == nil, thread.itemVersion == nil,
              thread.turns.indices.last == turn, thread.turns.last?.updatedTaskIDs?.isEmpty != false
        else { return nil }
        return .more(turn: turn, revision: revision)
    }

    func taskListResultIndex(_ query: HomeScopeQuery, in id: UUID) -> Int? {
        switch query {
        case let .start(status, version):
            guard version == revision, taskListChoices.contains(where: { $0.value == status }),
                  !conversations.contains(where: { $0.id == id }) else { return nil }
            return 0
        case let .more(turn, _):
            guard nextTaskPage(id) == query else { return nil }
            return turn + 1
        }
    }
}

struct HomeAgentTaskListMenu: View {
    let choices: [DesktopOption<WorkStatus>]
    let start: (WorkStatus) -> Void
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        SettingsActions {
            DesktopActionMenu(L10n.text("View tasks by status")) {
                ForEach(choices, id: \.value) { choice in
                    Button(choice.title) { start(choice.value) }
                        .accessibilityIdentifier("home-agent-tasks-\(choice.value.rawValue)")
                }
            }
            .accessibilityIdentifier("home-agent-tasks")
            Text(L10n.text("Opens a new conversation and keeps your draft."))
                .desktopUIFont(.callout)
                .foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
