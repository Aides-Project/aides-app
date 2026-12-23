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

/// A confirmation remains valid only for the original chat, policy version,
/// and authenticated connection, including when a second device edits it.
@MainActor
struct ApprovalModeTarget {
    let chat: Chat
    let session: ChatSession
    let saved: Bool

    init?(_ chat: Chat, workspace: Workspace) {
        guard let session = ChatSession(workspace) else { return nil }
        self.chat = chat
        self.session = session
        saved = workspace.state.chats.contains { $0.id == chat.id }
    }

    func available(in workspace: Workspace) -> Bool {
        guard ChatSession(workspace) == session else { return false }
        let live = workspace.state.chats.first { $0.id == chat.id }
        return (live != nil) == saved && live?.archivedAt == nil && live?.approval?.version == chat.approval?.version
    }
}

struct ApprovalMenu: View {
    let workspace: Workspace
    let chat: Chat
    let model: ModelProfile?
    @ViewState private var choosing = false
    @ViewState private var prompt: ApprovalModeTarget?
    @ViewState private var proposal: ProjectSelection?

    var body: some View {
        let mode = workspace.approvalMode(for: chat)
        let current = workspace.state.chats.first { $0.id == chat.id } ?? chat
        let title = L10n.text(mode.label)
        ChatToolbarSelector(title: title, warning: mode == .full) { choosing = true }
        .fixedSize()
        .help(title + " · " + workspace.executionDevice)
        .accessibilityLabel(title)
        .accessibilityIdentifier("approval-menu")
        .popover(isPresented: $choosing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.text("This chat’s approval mode applies on every workspace device."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary)
                Text(workspace.executionDevice).desktopUIFont(.callout).foregroundStyle(.secondary)
                ForEach(ApprovalMode.allCases, id: \.self) { option in
                    Button {
                        choosing = false
                        guard mode != option, let target = ApprovalModeTarget(current, workspace: workspace) else { return }
                        if option == .full { prompt = target }
                        else {
                            Task {
                                guard target.available(in: workspace) else { return }
                                await workspace.chooseApproval(option, for: target.chat)
                            }
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: "checkmark").opacity(mode == option ? 1 : 0)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(L10n.text(option.label))
                                Text(L10n.text(option.explanation)).desktopUIFont(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                if chat.projectID != nil {
                    Divider()
                    if workspace.project(for: chat)?.checkBinding == nil {
                        Text(L10n.text("Choose a check folder in Project Settings."))
                    } else if model?.kind.isLocal != true {
                        Text(L10n.text("Choose a local model for a project check."))
                    } else if let project = workspace.project(for: chat), let area = chat.areaID,
                              let binding = project.checkBinding, let model {
                        Button(L10n.text("Project check for next message…")) {
                            choosing = false
                            proposal = ProjectSelection(modelID: model.id, projectID: project.id, areaID: area,
                                binding: binding, mode: mode, policy: current.approval?.version, runCheck: false, report: nil)
                        }
                    }
                }
            }
            .padding(16)
            .frame(width: 330, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .alert(L10n.text("Allow full access for this chat?"), isPresented: Binding(
            get: { prompt?.available(in: workspace) == true }, set: { if !$0 { prompt = nil } }
        ), presenting: prompt) { original in
            Button(L10n.text("Allow full access"), role: .destructive) {
                Task {
                    guard original.available(in: workspace) else { return }
                    await workspace.chooseApproval(.full, for: original.chat, confirmed: true)
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L10n.text("This chat’s approval mode applies on every workspace device.") + "\n" + workspace.executionDevice + "\n" + L10n.text("Aides can run eligible steps without asking each time. Access stays within this chat’s authorized scope. Area limits, denials, outbound checks, isolation and required human approvals still apply."))
        }
        .sheet(item: $proposal) { selection in
            if workspace.canUse(selection, for: chat, model: model), let project = workspace.project(for: chat) {
                ProjectCheckForm(workspace: workspace, chatID: chat.id, projectName: project.name, selection: selection)
            } else {
                VStack {
                    Text(L10n.text("Review the project check and select it again."))
                    Button(L10n.text("Close")) { proposal = nil }
                }.padding()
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
                    .foregroundStyle(.secondary)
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

private struct ProjectCheckForm: View {
    let workspace: Workspace
    let chatID: UUID
    let projectName: String
    let selection: ProjectSelection
    private var binding: CheckBinding { selection.binding }
    @Environment(\.dismiss) private var dismiss
    @ViewState private var runCheck = false
    @ViewState private var write = false
    @ViewState private var report = "report.md"

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(projectName).desktopUIFont(.headline)
            Text(workspace.executionDevice)
            Text(L10n.text("Inspect check.sh in the selected project folder for this message only."))
            Text(L10n.text(binding.platform.label)).foregroundStyle(.secondary)
            if binding.platform != .untrustedMac {
                Toggle(L10n.text("Run check.sh"), isOn: $runCheck)
                if runCheck {
                    if binding.platform == .linux {
                        LinuxPreparationNote()
                    } else {
                        Text(L10n.text("An isolated copy runs with /bin/sh -eu. Shell built-ins only. No network access."))
                    }
                    if binding.canReport {
                        Toggle(L10n.text("Create and verify a Markdown report"), isOn: $write)
                        if write {
                            TextField(L10n.text("Filename"), text: $report).desktopInput()
                            Text(L10n.text("Use 1–77 letters (A–Z, a–z), digits, underscores or hyphens, starting with a letter or digit. End with .md. Existing files stay unchanged."))
                                .desktopUIFont(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Add to next message")) {
                    var choice = selection
                    choice.runCheck = runCheck
                    choice.report = runCheck && write && binding.canReport ? report : nil
                    workspace.projectSelections[chatID] = choice
                    dismiss()
                }
                .disabled(workspace.isWorking || (runCheck && write && !ProjectSelection.validName(report)))
            }
        }.padding(20).frame(width: 440).fixedSize(horizontal: false, vertical: true)
    }
}
