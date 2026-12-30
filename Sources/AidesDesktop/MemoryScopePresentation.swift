import AidesCore
import SwiftUI

extension ContextScope {
    func scopeTitle(in state: AppState) -> String {
        switch self {
        case .global: return L10n.text("Workspace")
        case .area(let id):
            guard let name = state.areas.first(where: { $0.id == id })?.name,
                  ModelContent.classify(name) != .credential else { return L10n.text("Area") }
            return ccText("Area “\(name)”", "领域「\(name)」")
        case .project(let id):
            guard let name = state.projects.first(where: { $0.id == id })?.name,
                  ModelContent.classify(name) != .credential else { return L10n.text("Project") }
            return ccText("Project “\(name)”", "项目「\(name)」")
        case .chat(let id):
            guard let chat = state.chats.first(where: { $0.id == id }),
                  ModelContent.classify(chat.title) != .credential else { return L10n.text("Chat") }
            return ccText("Chat “\(chatTitle(chat))”", "对话「\(chatTitle(chat))」")
        }
    }

    var lookupEffect: String {
        let scope = switch self {
        case .global: ccText("chats in this workspace", "本工作区的聊天")
        case .area: ccText("chats in this Area", "本领域的聊天")
        case .project: ccText("chats in this project", "本项目的聊天")
        case .chat: ccText("this chat", "本聊天")
        }
        return ccText("Allows on-demand lookup of \(scope) within approved limits. Home can also use related tasks.",
                      "允许在已授权范围内按需查阅\(scope)。主页也可使用相关任务。")
    }

    var memoryEffect: String {
        switch self {
        case .global: ccText("Workspace memories can be used across chats.", "工作区记忆可跨对话使用。")
        case .area: ccText("Area instructions also apply to its projects.", "领域的常驻指令也适用于下属项目。")
        case .project: ccText("For the same issue, your current request takes priority, then project instructions, then area instructions.",
                              "同一事项以当前要求为先，其次是项目指令，再是领域指令。")
        case .chat: ccText("Entries saved here apply only to this chat.", "保存在这里的条目仅适用于本对话。")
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
            DisclosureGroup(ccText("Other sources in scope", "可用的上级来源"), isExpanded: $expanded) {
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
                                    Text(ccText(count == 1 ? "1 saved memory" : "\(count) saved memories", "\(count) 条已保存记忆"))
                                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                                }
                                Button(ccText("Manage", "管理")) { open(parent) }
                                    .accessibilityLabel(ccText("Manage \(name)", "管理\(name)"))
                                    .accessibilityIdentifier("memory-parent")
                            }
                        }
                        Text(ccText("Use the buttons above to manage saved memories and standing instructions for each scope.",
                                    "可在上方管理对应范围的记忆和常驻指令。"))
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
