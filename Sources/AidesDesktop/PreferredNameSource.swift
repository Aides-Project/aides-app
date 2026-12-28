import AidesCore
import SwiftUI

enum NameDraftText {
    static var reselect: String {
        ccText("Your draft is still here. Select your preferred name again or remove it before sending.",
               "草稿已保留。发送前请重新选择称呼，或将其从本条消息移除。")
    }
}

struct NameDraftWarning: View {
    let workspace: Workspace
    let draft: UUID
    let available: Bool
    let review: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NameDraftText.reselect).fixedSize(horizontal: false, vertical: true)
            SettingsActions(alignment: .leading) {
                Button(ccText("Select again", "重新选择"), action: review).disabled(!available)
                Button(ccText("Remove from this message", "从本条消息移除")) { workspace.clearSources(in: draft) }
            }.disabled(workspace.isWorking)
        }
        .desktopUIFont(.callout)
        .accessibilityIdentifier("name-draft-reselect")
    }
}

struct PreferredNameSource: View {
    let workspace: Workspace
    let chat: Chat
    let target: ChatTurnTarget
    let options: ContextOptions
    let attached: Bool
    @Binding var selection: TurnSelection
    @ViewState private var preview: PreferredNamePreview?
    @ViewState private var loading = false
    @ViewState private var failed = false

    var body: some View {
        Section {
            if options.supportsPreferredName != true || target.workspaceID == nil {
                Text(ccText("Update the workspace host to use a preferred name.", "请更新工作区主机以使用称呼。"))
            } else if !target.route.kind.supportsPreferredName {
                Text(ccText("To draft with your preferred name, close this panel and choose a local model. Your draft stays here.",
                            "如需用称呼起草，请关闭此面板并选择本地模型。草稿会保留。"))
            } else if !workspace.canUseMessageOnly(in: chat.id, attached: attached) ||
                        (selection.hasChoices && selection.preferredName == nil) {
                Text(ccText("Remove other sources, attachments, targets and actions first.",
                            "请先移除其他来源、附件、目标设备和操作。"))
            } else {
                Text(ccText("Only this message and your name go to the host’s local model. No history, instructions or tools. The reply stays in this chat on paired devices. A name you give in this message takes priority.",
                            "只把本条消息和称呼交给主机的本地模型，不带前文、个人指令或工具。回复会保留在聊天中，已配对设备可见。本条写明的称呼优先。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let preview, let name = preview.name, let use = preview.use {
                    Text(verbatim: name).privacySensitive().textSelection(.enabled)
                    if selection.preferredName != use {
                        Button(ccText("Select this name", "选择此称呼")) {
                            var next = target.initialSelection(options.revision)
                            next.preferredName = use
                            selection = next
                        }.accessibilityIdentifier("name-choose")
                    }
                } else if preview != nil {
                    Text(ccText("Not set. Add a preferred name in Settings → About me.",
                                "尚未设置。可在「设置 → 关于我」添加称呼。"))
                } else if loading {
                    ProgressView().controlSize(.small)
                } else {
                    if failed { Text(NameDraftText.reselect).foregroundStyle(DesktopWarning()) }
                    Button(ccText("Review preferred name", "查看我的称呼")) { fetch() }
                        .accessibilityIdentifier("name-review")
                }
                if selection.preferredName != nil {
                    Button(ccText("Remove preferred name", "移除称呼")) {
                        selection = target.initialSelection(options.revision)
                        preview = nil
                    }
                }
            }
        } header: { Text(ccText("Preferred name for a local draft", "用我的称呼在本地起草")) }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func fetch() {
        guard let id = target.workspaceID else { return }
        loading = true
        failed = false
        let revision = workspace.state.revision
        Task {
            defer { loading = false }
            do {
                let result: PreferredNamePreview = try await workspace.authenticated().post(
                    ["about-me", "preferred-name"], body: PreferredNameRequest(
                        workspace: id, draft: OptionsRequest(chat), model: target.route))
                guard revision == workspace.state.revision, ChatSession(workspace) == target.session,
                      id == workspace.currentWorkspaceID else { failed = true; return }
                preview = result
            } catch { failed = true }
        }
    }
}
