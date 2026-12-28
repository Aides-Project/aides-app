import AidesCore
import SwiftUI

enum NameReview: Equatable {
    case idle, loading(UUID), unavailable, selected(PreferredNameUse), removing

    func allows(_ selection: TurnSelection, constrained: Bool) -> Bool {
        switch self {
        case .loading, .unavailable: false
        case .idle: !constrained || selection.preferredName != nil
        case .selected(let use): selection.preferredName == use
        case .removing: !selection.hasChoices
        }
    }
}

enum NameDraftIssue {
    case reselect, offline, legacy, changed, cloud

    var text: String {
        switch self {
        case .cloud:
            ccText("Draft kept. Switch to a local model, then select your preferred name again.",
                   "草稿已保留。请先切回本地模型，再重新选择称呼。")
        case .legacy:
            ccText("Draft kept. Update the workspace host before selecting your preferred name again.",
                   "草稿已保留。请先更新工作区主机，再重新选择称呼。")
        case .offline:
            ccText("Draft kept. Reconnect to the workspace host before selecting your preferred name again.",
                   "草稿已保留。请重新连接工作区主机，再选择称呼。")
        case .changed:
            ccText("Draft kept. That selection is no longer valid. Check the current name before sending.",
                   "草稿已保留。之前的选择已失效，发送前请重新核对当前称呼。")
        case .reselect:
            ccText("Your draft is still here. Select your preferred name again or remove it before sending.",
                   "草稿已保留。发送前请重新选择称呼，或将其从本条消息移除。")
        }
    }
}

struct NameDraftWarning: View {
    let workspace: Workspace
    let draft: UUID
    let available: Bool
    let needsLocalModel: Bool
    let chooseModel: () -> Void
    let review: () -> Void
    private var issue: NameDraftIssue {
        guard ChatSession(workspace) != nil else { return .offline }
        if needsLocalModel { return .cloud }
        return workspace.nameDraftIssues[draft] ?? .reselect
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(issue.text).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("name-draft-reselect")
            SettingsActions(alignment: .leading) {
                if issue == .cloud {
                    Button(ccText("Choose a local model", "选择本地模型"), action: chooseModel)
                        .accessibilityIdentifier("name-choose-local")
                } else if issue != .offline {
                    Button(issue == .legacy ? ccText("Check again after updating", "更新后重新核对")
                           : ccText("Select again", "重新选择"), action: review).disabled(!available)
                }
                Button(ccText("Remove from this message", "从本条消息移除")) { workspace.clearSources(in: draft) }
            }.disabled(workspace.isWorking)
        }
        .desktopUIFont(.callout)

    }
}

struct PreferredNameSource: View {
    let workspace: Workspace
    let chat: Chat
    let target: ChatTurnTarget
    let options: ContextOptions
    let attached: Bool
    @Binding var selection: TurnSelection
    @Binding var review: NameReview
    @ViewState private var preview: PreferredNamePreview?
    private var loading: Bool {
        if case .loading = review { return true }
        return false
    }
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
                Text(ccText("Only this message and your name go to the host’s local model. No history, personal instructions or tools. A name you give for yourself in this message takes priority. The reply stays in this chat on paired devices.",
                            "只把本条消息和你的称呼交给主机的本地模型，不带前文、个人指令或工具。你在本条消息中为自己指定的称呼优先。回复会保留在聊天中，已配对设备可见。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                if let preview, let name = preview.name, let use = preview.use {
                    Text(verbatim: name).privacySensitive().textSelection(.enabled)
                    if selection.preferredName == use {
                        Text(ccText("Selected. Choose “Use name once” to confirm.",
                                    "已选中。点「仅本次使用称呼」确认。")).foregroundStyle(DesktopSecondary())
                    }
                } else if preview != nil {
                    Text(ccText("Not set. Add a preferred name in Settings → About me.",
                                "尚未设置。可在「设置 → 关于我」添加称呼。"))
                } else if loading {
                    ProgressView(ccText("Checking your preferred name for this message…", "正在核对本次称呼…"))
                        .controlSize(.small).accessibilityIdentifier("name-preview-waiting")
                } else {
                    if failed {
                        Text(ccText("Couldn’t check your name. Try again or choose another source.",
                                    "未能核对称呼。请重试，或返回其他来源。")).foregroundStyle(DesktopWarning())
                    }
                    if selection.preferredName != nil {
                        Text(ccText("Already selected for this message. You can check the name again.",
                                    "本条消息已选择称呼，可再次核对。"))
                    }
                    Button(selection.preferredName == nil ? ccText("Review and select name…", "查看并选择称呼…")
                           : ccText("Check name again…", "重新核对称呼…")) { fetch() }
                        .accessibilityIdentifier("name-review")
                }
                if review == .unavailable {
                    Button(ccText("Continue without selecting a name", "返回其他来源")) {
                        selection = target.initialSelection(options.revision)
                        review = .idle
                        failed = false
                        preview = nil
                    }
                }
                if selection.preferredName != nil {
                    Button(ccText("Deselect name", "取消选用")) {
                        selection = target.initialSelection(options.revision)
                        review = workspace.nameDrafts.contains(chat.id) ? .removing : .idle
                        preview = nil
                    }
                }
            }
        } header: { Text(ccText("Preferred name for a local draft", "用我的称呼在本地起草")) }
        .fixedSize(horizontal: false, vertical: true)
        .onDisappear {
            if loading { review = .unavailable }
            preview = nil
        }
    }

    private func fetch() {
        guard let id = target.workspaceID else { return }
        let key = UUID()
        selection = target.initialSelection(options.revision)
        preview = nil
        review = .loading(key)
        failed = false
        let revision = workspace.state.revision
        Task {
            defer {
                if review == .loading(key) {
                    review = .unavailable
                    failed = preview == nil
                }
            }
            do {
                let result: PreferredNamePreview = try await workspace.authenticated().post(
                    ["about-me", "preferred-name"], body: PreferredNameRequest(
                        workspace: id, draft: OptionsRequest(chat), model: target.route))
                guard review == .loading(key), revision == workspace.state.revision, ChatSession(workspace) == target.session,
                      id == workspace.currentWorkspaceID else { failed = true; return }
                guard !selection.hasChoices || selection.preferredName != nil,
                      workspace.canUseMessageOnly(in: chat.id, attached: attached) else { return }
                if let use = result.use, let name = result.name, !name.trimmed.isEmpty {
                    var next = target.initialSelection(options.revision)
                    next.preferredName = use
                    guard target.accepts(next, in: options) else { failed = true; return }
                    selection = next
                    review = .selected(use)
                } else if result.use != nil || result.name != nil {
                    failed = true
                    return
                }
                preview = result
            } catch { failed = true }
        }
    }
}
