import AidesCore
import AppKit
import SwiftUI

/// Match the host contract, never a repository, package ID, or operation name.
enum GitPermission: String, CaseIterable {
    case summary, status, history, branches, diff, stage, commit

    init?(_ operation: ComponentJSON) {
        guard let execution = operation["execution"], execution.text("adapter") == "host",
              execution["version"] == .number(1), execution.text("capability") == "command",
              execution["profile"]?.text("id") == "git",
              operation["resources"] == .array([.string("repository")]) else { return nil }
        self.init(rawValue: execution.text("action"))
    }

    static func repository(_ connector: ComponentJSON?) -> Bool {
        guard let ops = connector?.items("operations"), !ops.isEmpty else { return false }
        return ops.allSatisfy { GitPermission($0) != nil }
    }

    var label: String {
        switch self {
        case .summary: L10n.text("Read branch and change count")
        case .status: L10n.text("Read changed paths and staging status")
        case .history: L10n.text("Read commit history")
        case .branches: L10n.text("List local branches")
        case .diff: L10n.text("Read file differences")
        case .stage: L10n.text("Stage selected files after review")
        case .commit: L10n.text("Commit staged files locally after review")
        }
    }
}

extension BindingDraft {
    var repositoryAlias: String {
        get { value.strings("resources").joined(separator: "\n") }
        set { value = value.updating("resources", .array([.string(newValue)])) }
    }

    /// A new folder gets a fresh set of grants, even for a repeated name.
    mutating func changeRepository(revoke: Bool) {
        value = value.updating("operations", .array([])).updating("eligible", .bool(false))
            .updating("revokeDirectory", revoke ? .bool(true) : nil)
            .updating("resources", .array([]))
    }

    func canSaveRepository(selected: Bool, local: Bool, remote: ReadyResource? = nil) -> Bool {
        if let remote {
            guard !local, !selected, remote.scope == ResourceScope(target:remote.scope.target,binding:value) else { return false }
        }
        if value.flag("revokeDirectory") {
            return remote == nil && !selected && !value.text("directoryName").isEmpty && value.items("operations").isEmpty
        }
        guard !selected || local else { return false }
        if !value.flag("enabled") && !value.fieldID.isEmpty && !selected && remote == nil { return true }
        return (selected || remote != nil || !value.text("directoryName").isEmpty) &&
            FileAction.leaf(repositoryAlias.trimmed) && !value.items("operations").isEmpty
    }
}

struct ComponentGitPicker: View {
    let workspace: Workspace
    @Binding var draft: BindingDraft
    @Binding var directory: URL?
    @Binding var remote: ReadyResource?
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var picking: Task<Void, Never>?

    var body: some View {
        if workspace.isLocalMode {
            Label(workspace.deviceLabel(workspace.files.board.host), systemImage: workspace.serverDeviceSymbol).desktopUIFont(.callout)
            Button(L10n.text("Choose folder…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                guard picking == nil, let session = ChatSession(workspace), let parent = owner.window else { return }
                let host = workspace.files.board.host
                let original = draft.value
                panel.message = SourcePanel.bindingFolder + "\n" +
                    L10n.text("Give this repository a short alias. Chat requires a local model. Staging and committing each require approval.")
                picking = Task {
                    defer { picking = nil }
                    guard owner.window === parent, await SourcePanel.choose(panel, in: parent),
                          owner.window === parent, let choice = panel.url,
                          ChatSession(workspace) == session, workspace.isLocalMode,
                          workspace.files.board.host == host, draft.value == original else { return }
                    directory = choice
                    draft.changeRepository(revoke: false)
                }
            }
            .buttonStyle(.desktopFlat).disabled(picking != nil)
            .background { WorkspaceWindowAnchor(owner: owner) }
            .preference(key: SettingsBusyKey.self, value: picking != nil)
            .onDisappear { picking?.cancel(); picking = nil }
            .accessibilityIdentifier("git-choose-folder")
        } else {
            ResourceChoiceButton(workspace:workspace,title:L10n.text("Choose folder…")) {
                ResourceScope(target:$0,binding:draft.value)
            } selected: {
                remote = $0
                draft.changeRepository(revoke:false)
            }.accessibilityIdentifier("git-choose-folder")
        }
        if let directory {
            Label(directory.lastPathComponent, systemImage: "folder")
            DisclosureGroup(ccText("Full path", "完整路径")) {
                Text(verbatim: directory.path).textSelection(.enabled).desktopUIFont(.caption)
            }
        } else if let remote {
            Label(remote.name, systemImage: "folder")
            NativePanelFact(L10n.text("Resource device"), workspace.deviceLabel(remote.scope.target))
        } else if !draft.value.text("directoryName").isEmpty {
            Label(draft.value.text("directoryName"), systemImage: "folder")
            if !draft.value.flag("revokeDirectory") {
                Button(L10n.text("Revoke folder access"), role: .destructive) {
                    draft.changeRepository(revoke: true)
                }.buttonStyle(.desktopFlat).accessibilityIdentifier("git-revoke-folder")
            }
        }
        if draft.value.flag("revokeDirectory") {
            Text(L10n.text("Saving revokes repository access and clears all operations.")).desktopUIFont(.callout)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Repository alias"), text: $draft.repositoryAlias, onRevert: { [old = draft] in
                    draft.revertResourceEdit(to: old)
                })
                    .disabled(directory == nil && remote == nil && draft.value.text("directoryName").isEmpty)
                    .accessibilityIdentifier("git-alias")
                if !draft.repositoryAlias.isEmpty && !FileAction.leaf(draft.repositoryAlias.trimmed) {
                    Text(L10n.text("Enter a single name without a path.")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
                Text(L10n.text("Give this repository a short alias. Chat requires a local model. Staging and committing each require approval."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
