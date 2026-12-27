import AidesCore
import AppKit
import SwiftUI

extension ProjectEditKind {
    var reviewTitle: String {
        switch self {
        case .create: L10n.text("Create file")
        case .modify: L10n.text("Replace contents")
        case .move: L10n.text("Rename file")
        case .delete: L10n.text("Delete file")
        }
    }
}

private struct ProposedFile: Identifiable {
    let id = UUID()
    var name = ""
    var kind: ProjectEditKind = .create
    var destination = ""
    var text = ""
    var model = false
    var resource: ReadyResource?

    var writes: Bool { kind == .create || kind == .modify }
    var input: ProjectEditInput {
        ProjectEditInput(id: id, kind: kind, name: name, destination: kind == .move ? destination : nil,
                         text: writes && !model ? text : nil, model: writes && model)
    }
}

enum ProjectEditDelivery {
    case native(ProjectEditChoice)
    case references(ProjectEditSubmission)
}

struct ChatProjectEditProposal: View {
    let workspace: Workspace
    let project: UUID
    let area: UUID
    let run: UUID
    let binding: UUID
    let device: UUID
    let drafts: [String]
    let preview: (ProjectEditDelivery) -> Void
    @ViewState private var creation: ReadyResource?
    @ViewState private var folder: URL?
    @ViewState private var files: [ProposedFile] = []
    @ViewState private var invalidFolder = false
    @ViewState private var replacementFolder: URL?
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var choosing = false

    private var host: UUID? { workspace.files.board.host }
    private var nativePicker: Bool {
        workspace.isLocalMode && (host == nil || host == device)
    }

    private func scope(_ target: UUID, folder: Bool) -> ResourceScope {
        ResourceScope(target: target, project: project, area: area, binding: binding, run: run, folder: folder)
    }

    private var validInputs: Bool {
        let inputs = files.map(\.input)
        let count = inputs.filter(\.model).count
        return (count == 0 || count == drafts.count) && (try? ProjectEditChoice.validate(inputs)) != nil
    }

    private var choice: ProjectEditDelivery? {
        guard validInputs else { return nil }
        let inputs = files.map(\.input)
        if nativePicker {
            guard let folder else { return nil }
            return .native(ProjectEditChoice(run: run, binding: binding, device: device, folder: folder, items: inputs))
        }
        guard let host else { return nil }
        let tickets = files.compactMap { file -> UUID? in
            let create = file.kind == .create
            guard let resource = create ? creation : file.resource,
                  resource.requester == device, resource.scope == scope(host, folder: create),
                  create || resource.name.utf8.elementsEqual(file.name.utf8) else { return nil }
            return resource.id
        }
        guard let submission = try? ProjectEditSubmission(binding: binding, target: host, items: inputs, tickets: tickets)
        else { return nil }
        return .references(submission)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if nativePicker {
                Text(L10n.text("Choose the bound project folder. Only direct children are supported. Use up to 16 files, 64 KiB each and 256 KiB in total."))
            } else {
                Text(L10n.text("Choose existing files on the resource Mac. For new files, select the project folder once. Selections last up to two minutes and can be used in one preview."))
                Text(L10n.text("Use up to 16 files directly in the project folder, 64 KiB each and 256 KiB in total."))
                    .foregroundStyle(DesktopSecondary())
            }
            if drafts.isEmpty {
                DisclosureGroup(ccText("How to use model drafts", "如何使用模型草稿")) {
                    Text(L10n.text("For model drafts, start a new message with “Suggest file changes: ” and describe the complete files in order. Omit attachments, references and skills. You can also enter text here."))
                        .foregroundStyle(DesktopSecondary())
                }
            } else {
                Text(ccText("Assign all \(drafts.count) drafts in order or enter your own text.",
                            "按顺序分配全部 \(drafts.count) 份草稿，也可以自行填写内容。"))
            }
            if nativePicker {
                Button(L10n.text("Choose project folder…")) { Task { await choose(directory: true) } }
                if let folder {
                    Text(verbatim: folder.path).desktopCodeFont().textSelection(.enabled)
                }
            } else {
                ResourceDevices(workspace: workspace, requester: device)
                if let host, !workspace.files.board.profiles.contains(where: { $0.id == host && $0.online }) {
                    Text(L10n.text("Open Aides on the resource Mac for a new selection. Existing selections expire after two minutes."))
                        .foregroundStyle(DesktopSecondary())
                }
                if files.contains(where: { $0.kind == .create }) {
                    ResourceChoiceButton(workspace: workspace, title: L10n.text("Choose project folder…"),
                                         scope: { scope($0, folder: true) }) { ready in
                        if creation?.id != ready.id { workspace.discardResource(creation) }
                        creation = ready
                    }
                    if let creation { Text(verbatim: creation.name).desktopCodeFont() }
                }
            }
            ForEach($files) { $file in
                Divider()
                editor($file)
            }
            ViewThatFits(in: .horizontal) {
                HStack { addButtons }
                VStack(alignment: .leading) { addButtons }
            }
            if invalidFolder {
                Text(L10n.text("Select files directly inside this folder.")).foregroundStyle(DesktopWarning())
            }
            if !files.isEmpty {
                if files.contains(where: { $0.name.isEmpty || ($0.kind == .move && $0.destination.isEmpty) }) {
                    Text(ccText("Enter a name for each file to preview the changes.", "填写每个文件的名称后即可预览变更。"))
                        .foregroundStyle(DesktopSecondary())
                } else if !validInputs {
                    Text(L10n.text("Check names, sizes and draft assignments. Use unique names, keep the extension when renaming and exclude check.sh."))
                        .foregroundStyle(DesktopWarning())
                }
                Text(L10n.text("Preview allows the host to read these files and share the review with paired devices for up to 24 hours. Nothing is sent to the model. Writing requires a separate decision."))
                Button(L10n.text("Allow read and preview")) {
                    if let choice { preview(choice) }
                }
                .buttonStyle(.desktopFlatProminent)
                .disabled(choice == nil)
                .accessibilityIdentifier("project-edits-preview")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false).accessibilityHidden(true) }
        .disabled(choosing)
        .alert(ccText("Change project folder?", "更换项目文件夹？"), isPresented: Binding(
            get: { replacementFolder != nil }, set: { if !$0 { replacementFolder = nil } }
        ), presenting: replacementFolder) { target in
            Button(L10n.text("Cancel"), role: .cancel) {}
            Button(ccText("Change folder", "更换文件夹"), role: .destructive) {
                files.removeAll { $0.kind != .create }
                folder = target
            }
        } message: { target in
            Text(verbatim: ccText("This removes existing files and their edits from this proposal only. Files on disk stay unchanged.",
                                  "这会从本次提案中移除已选的现有文件及其编辑内容，磁盘文件保持不变。") + "\n" + target.path)
        }
        .preference(key: SettingsDraftKey.self, value: !files.isEmpty || creation != nil || folder != nil)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: choosing || replacementFolder != nil) }
        .onDisappear {
            workspace.discardResource(creation)
            for file in files { workspace.discardResource(file.resource) }
        }
    }

    @ViewBuilder private var addButtons: some View {
        if nativePicker {
            Button(L10n.text("Choose existing files…")) { Task { await choose(directory: false) } }
                .disabled(folder == nil || files.count >= 16)
        } else {
            ResourceChoiceButton(workspace: workspace, title: L10n.text("Choose existing files…"),
                                 scope: { scope($0, folder: false) }) { ready in
                if let i = files.firstIndex(where: { $0.name == ready.name && $0.kind != .create }) {
                    if files[i].resource?.id != ready.id { workspace.discardResource(files[i].resource) }
                    files[i].resource = ready
                } else if files.count < 16 {
                    files.append(ProposedFile(name: ready.name, kind: .modify, resource: ready))
                } else {
                    workspace.discardResource(ready)
                    invalidFolder = true
                }
            }
            .accessibilityIdentifier("project-edits-request-file")
        }
        Button(L10n.text("Add new file")) { files.append(ProposedFile()) }
            .disabled(files.count >= 16)
            .accessibilityIdentifier("project-edits-add-file")
    }

    @ViewBuilder private func editor(_ file: Binding<ProposedFile>) -> some View {
        let value = file.wrappedValue
        if value.kind != .create {
            Text(verbatim: ProjectLineDiff.visible(value.name)).desktopCodeFont()
        }
        HStack {
            if value.kind == .create {
                TextField(L10n.text("New file name"), text: file.name).desktopInput()
            } else {
                let operations = ProjectEditKind.allCases.filter { $0 != .create }
                DesktopPicker(L10n.text("File operation"), selection: file.kind, options: operations.map {
                    DesktopOption($0, $0.reviewTitle)
                }, showsLabel: false)
                .layoutPriority(1)
                Spacer(minLength: 0)
            }
            Button {
                workspace.discardResource(value.resource)
                files.removeAll { $0.id == value.id }
            } label: {
                Image(systemName: "xmark.circle")
            }.buttonStyle(DesktopIconButtonStyle()).accessibilityLabel(L10n.text("Remove from proposal"))
                .help(L10n.text("Remove from proposal"))
        }
        if value.kind == .move {
            TextField(L10n.text("Destination file name"), text: file.destination).desktopInput()
        } else if value.writes {
            if !drafts.isEmpty {
                Toggle(L10n.text("Use model draft"), isOn: file.model).toggleStyle(.checkbox)
            }
            if value.model {
                let index = files.prefix { $0.id != value.id }.filter { $0.input.model }.count
                if drafts.indices.contains(index) {
                    Text(L10n.text("Draft \(index + 1)")).fontWeight(.medium)
                    Text(verbatim: ProjectLineDiff.visible(String(drafts[index].prefix(120))))
                        .desktopCodeFont().lineLimit(3)
                }
            } else {
                Text(L10n.text("Complete proposed text"))
                if value.text.isEmpty {
                    Text(value.kind == .modify
                        ? ccText("Applying blank text will empty this file.", "应用空白内容将清空该文件。")
                        : ccText("Leaving this blank creates an empty file.", "留空会创建空文件。"))
                    .foregroundStyle(DesktopWarning())
                }
                TextEditor(text: file.text).desktopCodeFont().scrollContentBackground(.hidden)
                    .frame(height: 106).desktopInput(.multiline)
                    .accessibilityLabel(L10n.text("Complete proposed text"))
            }
        }
    }

    private func choose(directory: Bool) async {
        guard !choosing else { return }
        choosing = true
        defer { choosing = false }
        let panel = NSOpenPanel()
        panel.message = L10n.text("Select for preview only. Writing requires a separate decision.")
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = !directory
        panel.directoryURL = folder
        guard let parent = panelOwner.window, await SourcePanel.present(panel, in: parent),
              panelOwner.window === parent, let first = panel.url else { return }
        invalidFolder = false
        if directory {
            if folder != first, files.contains(where: { $0.kind != .create }) {
                replacementFolder = first
            } else {
                folder = first
            }
        } else {
            guard let folder, panel.urls.count <= 16 - files.count,
                  panel.urls.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path })
            else { invalidFolder = true; return }
            for url in panel.urls where !files.contains(where: { $0.name == url.lastPathComponent }) {
                files.append(ProposedFile(name: url.lastPathComponent, kind: .modify))
            }
        }
    }
}
