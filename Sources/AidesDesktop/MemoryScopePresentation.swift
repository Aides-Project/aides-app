import AidesCore
import SwiftUI

extension ContextScope {
    func scopeTitle(in state: AppState) -> String {
        switch self {
        case .global: return L10n.text("Workspace")
        case .area(let id):
            guard let name = state.areas.first(where: { $0.id == id })?.name,
                  ModelContent.classify(name) != .credential else { return L10n.text("Area") }
            return L10n.text("Area “\(name)”")
        case .project(let id):
            guard let name = state.projects.first(where: { $0.id == id })?.name,
                  ModelContent.classify(name) != .credential else { return L10n.text("Project") }
            return L10n.text("Project “\(name)”")
        case .chat(let id):
            guard let chat = state.chats.first(where: { $0.id == id }),
                  ModelContent.classify(chat.title) != .credential else { return L10n.text("Chat") }
            return L10n.text("Chat “\(chatTitle(chat))”")
        }
    }

    var lookupEffect: String {
        let scope = switch self {
        case .global: L10n.text("chats in this workspace")
        case .area: L10n.text("chats in this Area")
        case .project: L10n.text("chats in this project")
        case .chat: L10n.text("this chat")
        }
        return L10n.text("Allows on-demand lookup of \(scope) within approved limits. Home can also use related tasks.")
    }

    var memoryEffect: String {
        switch self {
        case .global: L10n.text("Workspace memories can be used across chats.")
        case .area: L10n.text("Area instructions also apply to its projects.")
        case .project: L10n.text("For the same issue, your current request takes priority, then project instructions, then area instructions.")
        case .chat: L10n.text("Entries saved here apply only to this chat.")
        }
    }
}

/// Only present the original editor. A parent edit never changes the
/// scope, draft or search of the page underneath.
struct MemoryOwner: Identifiable {
    let id: ContextScope
    let session: ChatSession
    let origin: ContextScope

    @MainActor func available(in workspace: Workspace) -> Bool {
        guard session == ChatSession(workspace),
              let path = MemoryScopeOptions.parents(of: origin, in: workspace.state) else { return false }
        return id == origin || path.contains(id)
    }
}

struct MemoryOriginSheet: View {
    let workspace: Workspace
    let owner: MemoryOwner
    @Environment(\.dismiss) private var dismiss
    @ViewState private var exit = ChatSheetExit()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let valid = owner.available(in: workspace)
            ReadingHeader(title: valid ? owner.id.scopeTitle(in: workspace.state) : L10n.text("Memory"),
                          identifier: "memory-owner", back: { exit.request(dismiss) }) { exit.request(dismiss) }
                .padding(12)
            if valid {
                MemorySettingsView(workspace: workspace, initial: owner.id, fixedScope: true)
            } else {
                ContentUnavailableView(L10n.text("This memory scope is no longer available."),
                                       systemImage: "exclamationmark.triangle")
            }
        }
        .managementSheetSize().privacySensitive().chatSheetExit($exit)
    }
}

struct MemoryInheritance: View {
    let state: AppState
    let scope: ContextScope
    let settings: MemorySettings
    let open: (ContextScope) -> Void
    @ViewState private var expanded = false

    var body: some View {
        if let parents = MemoryScopeOptions.parents(of: scope, in: state), !parents.isEmpty {
            DisclosureGroup(L10n.text("Other sources in scope"), isExpanded: $expanded) {
                if expanded {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(parents, id: \.self) { parent in
                            let name = parent.scopeTitle(in: state)
                            let entries = MemorySections.current(settings, scope: parent)
                            SettingsPairLayout(labelWidthLimit: 150) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: name).desktopUIFont(.body, weight: .semibold)
                                    ForEach(entries.instructions) { note in
                                        Text(verbatim: note.value).lineLimit(3)
                                    }
                                    let count = entries.saved.count
                                    Text(L10n.plural("memoryScopePresentation.savedMemories", count: count))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                }
                                Button(L10n.text("Manage")) { open(parent) }
                                    .accessibilityLabel(L10n.text("Manage \(name)", id: "memoryScopePresentation.manage"))
                                    .accessibilityIdentifier("memory-parent")
                            }
                        }
                        Text(L10n.text("Use the buttons above to manage saved memories and standing instructions for each scope."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 8)
                }
            }
            .accessibilityIdentifier("memory-inherited")
        }
    }
}
