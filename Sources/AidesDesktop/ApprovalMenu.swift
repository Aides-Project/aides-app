import AidesCore
import SwiftUI

extension ApprovalMode {
    var label: LocalizedText {
        switch self {
        case .ask: "Ask for approval"
        case .delegate: "Approve for me"
        case .full: "Full access"
        }
    }

    var explanation: LocalizedText {
        switch self {
        case .ask: "Ask me before taking an extra step that needs permission."
        case .delegate: "Let the local reviewer decide eligible requests. If unavailable, ask me or pause."
        case .full: "Skip routine prompts within the permissions of this chat."
        }
    }
}

extension ChatApprovalChoice {
    var label: LocalizedText {
        switch self {
        case .project: "Project permissions"
        case .mode(let mode): mode.label
        }
    }

    func explanation(for chat: Chat) -> LocalizedText {
        switch self {
        case .project: "Ask before checks. Confirm “Suggest file changes” separately. Direct editing can skip a second review for eligible saves."
        case .mode(.ask) where chat.projectID != nil: "Ask before running checks and before editing project files, even in folders set to direct editing."
        case .mode(.delegate) where chat.projectID != nil: "Let the local reviewer decide eligible requests. File access limits still apply. You confirm manual proposals."
        case .mode(let mode): mode.explanation
        }
    }
}

/// A confirmation remains valid only for the original chat, policy version,
/// and authenticated connection, including when a second device edits it.
@MainActor
struct ApprovalModeTarget {
    let chat: Chat
    let session: ChatSession
    let saved: Bool
    let workspaceID: UUID?
    let choice: ChatApprovalChoice

    init?(_ chat: Chat, workspace: Workspace) {
        guard let session = ChatSession(workspace) else { return nil }
        self.chat = chat
        self.session = session
        workspaceID = workspace.currentWorkspaceID
        choice = workspace.approvalChoice(for: chat)
        saved = workspace.state.chats.contains { $0.id == chat.id }
    }

    func available(in workspace: Workspace) -> Bool {
        guard ChatSession(workspace) == session, workspaceID == workspace.currentWorkspaceID,
              workspace.approvalChoice(for: chat) == choice, chat.archivedAt == nil else { return false }
        guard let live = workspace.state.chats.first(where: { $0.id == chat.id }) else { return !saved }
        return saved && live.archivedAt == nil && live.areaID == chat.areaID && live.projectID == chat.projectID
            && live.approval?.version == chat.approval?.version
    }
}

private struct ApprovalConfirmation {
    let target: ApprovalModeTarget
    let option: ChatApprovalChoice

    var title: LocalizedText {
        option == .project ? "Use project permissions for this chat?" : "Allow full access for this chat?"
    }

    var action: LocalizedText {
        option == .project ? "Use project permissions" : "Allow full access"
    }

    var warning: LocalizedText {
        option == .project
            ? "A message alone won’t edit project files. Use “Suggest file changes” below a project reply to preview and confirm a change. In folders with direct editing, eligible actions can create or edit ordinary text files without another prompt. Saving a weekly reading report creates a new file without overwriting files. Sensitive changes still require review or are blocked."
            : "Aides can run eligible steps without asking each time. Access stays within this chat’s authorized scope. Area limits, denials, outbound checks, isolation and required human approvals still apply."
    }
}

struct ApprovalMenu: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile?
    @Environment(\.desktopPalette) private var palette
    @ViewState private var hovered: ChatApprovalChoice?
    @ViewState private var choosing = false
    @ViewState private var prompt: ApprovalConfirmation?
    @ViewState private var proposal: ProjectCheckReview?

    var body: some View {
        let mode = workspace.approvalChoice(for: chat)
        let current = workspace.state.chats.first { $0.id == chat.id } ?? chat
        let title = L10n.text(mode.label)
        ChatToolbarSelector(title: title, warning: mode == .mode(.full)) { choosing = true }
        .fixedSize()
        .help(title + "\n" + workspace.executionDevice)
        .accessibilityLabel(title)
        .accessibilityIdentifier("approval-menu")
        .desktopPopover(isPresented: $choosing, width: 350) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("This chat’s approval mode applies on every workspace device."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                Text(workspace.executionDevice).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                ForEach(ChatApprovalChoice.options(for: current), id: \.self) { option in
                    Button {
                        choosing = false
                        guard mode != option, let target = ApprovalModeTarget(current, workspace: workspace) else { return }
                        if option.needsConfirmation { prompt = ApprovalConfirmation(target: target, option: option) }
                        else {
                            Task {
                                guard target.available(in: workspace) else { return }
                                await workspace.chooseApprovalChoice(option, for: target.chat)
                            }
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L10n.text(option.label))
                                Text(L10n.text(option.explanation(for: current))).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark").foregroundStyle(palette.focus)
                                .opacity(mode == option ? 1 : 0).accessibilityHidden(true)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(6)
                        .background(mode == option ? palette.selection.background :
                                    hovered == option ? palette.hover.background : .clear, in: .rect(cornerRadius: 8))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in
                        if inside { hovered = option } else if hovered == option { hovered = nil }
                    }
                    .accessibilityAddTraits(mode == option ? .isSelected : [])
                }
                if chat.projectID != nil {
                    Divider()
                    if workspace.project(for: chat)?.checkBinding == nil {
                        Text(L10n.text("Choose a check folder in Project Settings."))
                    } else if model?.kind.isLocal != true {
                        Text(L10n.text("Choose a local model for a project check."))
                    } else if workspace.turnSelections[chat.id]?.stagesHostTools == true {
                        Text(verbatim: ChatAgentToolReview.incompatible)
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    } else if workspace.turnSelections[chat.id]?.excludesProjectCheck == true {
                        Text(L10n.text("Turn off the one-message source limit before adding a project check."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let model {
                        Button(L10n.text("Project check for next message…")) {
                            choosing = false
                            proposal = ProjectCheckReview(workspace: workspace, chat: current, model: model)
                        }.desktopLink()
                    }
                }
            }
            .desktopUIFont(.body, weight: .regular)
            .fontWeight(.regular)
            .onDisappear { hovered = nil }
        }
        .onChange(of: chat.id) { choosing = false }
        .onChange(of: workspace.connectionRevision) { choosing = false }
        .onChange(of: current.approval?.version) { choosing = false }
        .alert(L10n.text(prompt?.title ?? "Allow full access for this chat?"), isPresented: Binding(
            get: { prompt?.target.chat.id == chat.id && prompt?.target.available(in: workspace) == true }, set: { if !$0 { prompt = nil } }
        ), presenting: prompt) { original in
            Button(L10n.text(original.action), role: .destructive) {
                Task {
                    let target = original.target
                    guard target.chat.id == chat.id, !workspace.isWorking, target.available(in: workspace) else { return }
                    await workspace.chooseApprovalChoice(original.option, for: target.chat, confirmed: true)
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.cancelAction)
        } message: { original in
            Text(chatTitle(original.target.chat) + "\n" + L10n.text("This chat’s approval mode applies on every workspace device.") + "\n" + workspace.executionDevice + "\n" + L10n.text(original.warning))
        }
        .onChange(of: prompt?.target.available(in: workspace)) { _, valid in
            if valid == false { prompt = nil }
        }
        .managementFocusRestore(coveredBy: prompt != nil || proposal != nil)
        .sheet(item: $proposal) { review in
            if review.available(in: workspace, chat: chat), let project = workspace.project(for: chat) {
                ProjectCheckForm(workspace: workspace, chat: chat, projectName: project.name, review: review)
            } else {
                VStack {
                    Text(L10n.text("Review the project check and select it again."))
                    Button(L10n.text("Close")) { proposal = nil }.buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                }.padding()
                .modalBackdropDismiss { proposal = nil }
            }
        }
        .disabled(workspace.isWorking || workspace.isConnectionBusy || !workspace.isConnected)
    }
}

/// Refresh only while delegated approval is selected, without retaining prompts.
struct ReviewerNotice: View {
    let workspace: Workspace
    @ViewState private var state: OperationReviewerStatus.State?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state != nil && state != .ready {
                Label(L10n.text("Reviewer not ready. Aides will ask you or pause."), systemImage: "exclamationmark.circle")
                    .desktopUIFont(.caption)
                    .foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: workspace.isConnected ? workspace.deviceID : nil) {
            state = nil
            guard workspace.isConnected, !workspace.isPreview else { return }
            while !Task.isCancelled {
                do {
                    let info: OperationReviewerStatus = try await workspace.authenticated().get(["local-models", "operation-reviewer"])
                    state = info.state
                } catch is CancellationError { return }
                catch { state = .unavailable }
                do { try await Task.sleep(for: .seconds(state == .loading ? 2 : 20)) }
                catch { return }
            }
        }
    }
}

@MainActor
struct ProjectCheckReview: Identifiable {
    let id = UUID()
    let approval: ApprovalModeTarget
    let selection: ProjectSelection
    let route: ChatModelRoute
    let host: UUID?

    init?(workspace: Workspace, chat: Chat, model: ModelProfile) {
        guard workspace.turnSelections[chat.id]?.excludesProjectCheck != true,
              let approval = ApprovalModeTarget(chat, workspace: workspace),
              let area = chat.areaID, let project = workspace.project(for: chat), let binding = project.checkBinding,
              model.kind.isLocal, let route = ChatModelRoute(model, in: workspace.state) else { return nil }
        self.approval = approval
        self.route = route
        host = workspace.files.board.host
        selection = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area,
            binding: binding, mode: approval.choice.checkMode, policy: chat.approval?.version, runCheck: false, report: nil)
    }

    func available(in workspace: Workspace, chat: Chat) -> Bool {
        let live = workspace.state.chats.first { $0.id == chat.id } ?? chat
        let model = workspace.state.chatModels.first { $0.id == live.modelID }
        return approval.chat.id == chat.id && approval.available(in: workspace)
            && route.available(in: workspace.state) && host == workspace.files.board.host
            && workspace.canUse(selection, for: live, model: model)
    }

    func choice(run: Bool, report: String?) -> ProjectSelection? {
        guard !run || selection.binding.platform != .untrustedMac,
              report.map({ run && selection.binding.canReport && ProjectSelection.validName($0) }) ?? true else { return nil }
        var choice = selection
        choice.runCheck = run
        choice.report = report
        return choice
    }
}

private struct ProjectCheckForm: View {
    let workspace: Workspace
    let chat: Chat
    let projectName: String
    let review: ProjectCheckReview
    private var binding: CheckBinding { review.selection.binding }
    @Environment(\.dismiss) private var dismiss
    @ViewState private var runCheck = false
    @ViewState private var write = false
    @ViewState private var report = "report.md"

    private var choice: ProjectSelection? {
        guard workspace.turnSelections[chat.id]?.excludesProjectCheck != true else { return nil }
        return review.choice(run: runCheck, report: runCheck && write ? report : nil)
    }

    var body: some View {
        ChatEditSheet(title: L10n.text("Project checks"), action: L10n.text("Add to next message"),
                      dirty: runCheck || write || report != "report.md", busy: false,
                      canSubmit: choice != nil && !workspace.isWorking, submit: add) {
            Label(projectName, systemImage: "folder").desktopUIFont(.body, weight: .semibold)
            Text(workspace.workspaceHostLabel).desktopUIFont(.callout)
            SettingsDetail(L10n.text("Chat"), value: chatTitle(chat))
            if workspace.turnSelections[chat.id]?.excludesProjectCheck == true {
                Text(L10n.text("Turn off the one-message source limit before adding a project check."))
                    .foregroundStyle(DesktopWarning())
            }
            Text(L10n.text("Inspect check.sh in the selected project folder for this message only."))
            Text(L10n.text(binding.platform.label)).foregroundStyle(DesktopSecondary())
            if binding.platform != .untrustedMac {
                Toggle(L10n.text("Run check.sh"), isOn: $runCheck).toggleStyle(.switch)
                if runCheck {
                    if binding.platform == .linux {
                        LinuxPreparationNote()
                    } else {
                        Text(L10n.text("An isolated copy runs with /bin/sh -eu. Shell built-ins only. No network access."))
                    }
                    if binding.canReport {
                        Toggle(L10n.text("Create and verify a Markdown report"), isOn: $write).toggleStyle(.switch)
                        if write {
                            TextField("", text: $report).desktopInput(label: L10n.text("Filename"))
                                .accessibilityIdentifier("project-check-report-name")
                            Text(L10n.text("Use 1–77 letters (A–Z, a–z), digits, underscores or hyphens, starting with a letter or digit. End with .md. Existing files stay unchanged."))
                                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                        }
                    }
                }
            }
        }
    }

    private func add() {
        guard !workspace.isWorking,
              review.available(in: workspace, chat: chat), let choice else { return }
        workspace.projectSelections[chat.id] = choice
        dismiss()
    }
}
