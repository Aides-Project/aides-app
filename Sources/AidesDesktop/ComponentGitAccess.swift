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

    func canSaveRepository(selected: Bool, local: Bool) -> Bool {
        if value.flag("revokeDirectory") {
            return !selected && !value.text("directoryName").isEmpty && value.items("operations").isEmpty
        }
        guard !selected || local else { return false }
        if !value.flag("enabled") && !value.fieldID.isEmpty && !selected { return true }
        return (selected || !value.text("directoryName").isEmpty) &&
            FileAction.leaf(repositoryAlias.trimmed) && !value.items("operations").isEmpty
    }
}

struct ComponentGitPicker: View {
    let local: Bool
    let host: String
    @Binding var draft: BindingDraft
    @Binding var directory: URL?

    var body: some View {
        Label(host, systemImage: "desktopcomputer").desktopUIFont(.callout)
        Button(L10n.text("Choose folder…")) {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.resolvesAliases = false
            panel.begin { result in
                guard result == .OK, let choice = panel.url else { return }
                directory = choice
                draft.changeRepository(revoke: false)
            }
        }.disabled(!local).accessibilityIdentifier("git-choose-folder")
        if !local {
            Text(L10n.text("Choose the repository folder on the workspace host."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
        }
        if let directory {
            Text(verbatim: directory.path).textSelection(.enabled).desktopUIFont(.caption)
        } else if !draft.value.text("directoryName").isEmpty && !draft.value.flag("revokeDirectory") {
            Button(L10n.text("Revoke folder access") + " · " + draft.value.text("directoryName"), role: .destructive) {
                draft.changeRepository(revoke: true)
            }.accessibilityIdentifier("git-revoke-folder")
        }
        if draft.value.flag("revokeDirectory") {
            Text(L10n.text("Saving revokes repository access and clears all operations.")).desktopUIFont(.callout)
        } else {
            TextField("", text: $draft.repositoryAlias).desktopInput(label: L10n.text("Repository alias"))
                .disabled(directory == nil && draft.value.text("directoryName").isEmpty)
                .accessibilityIdentifier("git-alias")
            if !draft.repositoryAlias.isEmpty && !FileAction.leaf(draft.repositoryAlias.trimmed) {
                Text(L10n.text("Enter a single name without a path.")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            Text(L10n.text("Give this repository a short alias. Chat requires a local model. Staging and committing each require approval."))
                .desktopUIFont(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }
}
