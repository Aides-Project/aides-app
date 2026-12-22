import AidesCore
import SwiftUI

extension ProjectPlatform {
    var label: LocalizedText {
        switch self {
        case .untrustedMac: "Inspect only · execution blocked"
        case .trustedMac: "Trusted macOS script · isolated process"
        case .linux: "Linux script · isolated virtual machine"
        }
    }
}

struct LinuxPreparationNote: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.text("Only a copy of check.sh runs in an offline Linux guest. The project folder is never mounted."))
            Text(L10n.text("Running check.sh in Linux requires an Apple silicon server Mac with macOS 26 or later and the optional Linux support package."))
            Text(L10n.text("Initial setup requires approval to download about 359.2 MB. Aides never downloads this automatically or falls back to the macOS shell."))
            DisclosureGroup(L10n.text("Prepare a build with Linux support")) {
                Text(L10n.text("Run the preparation script from the source folder. Include the verified assets and signed helper when packaging Aides."))
                Text(verbatim: "scripts/macos/prepare-linux-vm.py --approve-download <NEW_DIRECTORY>")
                    .desktopUIFont(.caption, design: .monospaced).textSelection(.enabled)
            }
        }
        .desktopUIFont(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct ProjectFolderSettings: View {
    let workspace: Workspace
    let projectID: UUID

    var body: some View {
        if let project = workspace.state.projects.first(where: { $0.id == projectID }), let area = project.areaID {
            ProjectFolderForm(workspace: workspace, project: project, areaID: area).id(project.checkBinding?.id)
        }
    }
}

private struct ProjectFolderForm: View {
    let workspace: Workspace
    let project: Project
    let areaID: UUID
    @ViewState private var folder: URL?
    @ViewState private var platform = ProjectPlatform.untrustedMac
    @ViewState private var trusted = false
    @ViewState private var canReport = false
    private var binding: CheckBinding? { project.checkBinding }

    var body: some View {
        Form {
            Section {
                Text(workspace.executionDevice)
                if let binding {
                    Text(L10n.text(binding.platform.label))
                    if binding.platform == .linux && folder == nil { LinuxPreparationNote() }
                    if binding.canReport { Text(L10n.text("New reports allowed")) }
                    if workspace.isLocalMode {
                        Button(L10n.text("Remove folder access")) {
                            Task { await workspace.removeCheckFolder(binding.id, project: project.id) }
                        }
                    }
                }
            } header: {
                DesktopSectionHeader(project.name)
            }
            if workspace.isLocalMode && !workspace.isPreview {
                Section {
                    Text(L10n.text("Select the folder containing the check.sh file you reviewed. Only that script and optional new reports in this folder can be used."))
                    Button(L10n.text("Choose folder…")) { Task { await choose() } }
                    if let folder {
                        Text(verbatim: folder.path).textSelection(.enabled)
                        Picker(L10n.text("Execution"), selection: $platform) {
                            ForEach(ProjectPlatform.allCases, id: \.self) { value in
                                Text(L10n.text(value.label)).tag(value)
                            }
                        }.desktopSelectionControl()
                        .onChange(of: platform) { _, _ in trusted = false; canReport = false }
                        if platform == .linux { LinuxPreparationNote() }
                        if platform == .trustedMac {
                            Toggle(L10n.text("I reviewed and trust this macOS script."), isOn: $trusted)
                        }
                        if platform != .untrustedMac {
                            Toggle(L10n.text("Allow new Markdown reports here without overwriting files"), isOn: $canReport).toggleStyle(.switch)
                        }
                        Button(L10n.text("Use this folder")) {
                            guard let device = workspace.deviceID else { return }
                            let choice = ProjectFolderChoice(project: project.id, area: areaID, device: device,
                                folder: folder, platform: platform, canReport: canReport, previous: binding?.id)
                            Task { _ = await workspace.bindCheckFolder(choice) }
                        }
                        .disabled((platform == .trustedMac && !trusted) || workspace.deviceID == nil)
                    }
                }
            } else {
                Text(L10n.text("Choose a check folder in Project Settings on the server Mac."))
            }
            if let error = workspace.error { Text(L10n.error(error)).foregroundStyle(DesktopWarning()) }
        }
        .formStyle(.grouped)
        .disabled(!workspace.isConnected || workspace.isWorking || workspace.isConnectionBusy)
    }

    private func choose() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = false
        let result = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard result == .OK else { return }
        folder = panel.url
        platform = .untrustedMac
        trusted = false
        canReport = false
    }
}
