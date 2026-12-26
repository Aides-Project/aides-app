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

    var writes: Bool { kind == .create || kind == .modify }
    var input: ProjectEditInput {
        ProjectEditInput(id: id, kind: kind, name: name, destination: kind == .move ? destination : nil,
                         text: writes && !model ? text : nil, model: writes && model)
    }
}

struct ChatProjectEditProposal: View {
    let run: UUID
    let binding: UUID
    let device: UUID
    let drafts: [String]
    let preview: (ProjectEditChoice) -> Void
    @ViewState private var folder: URL?
    @ViewState private var files: [ProposedFile] = []
    @ViewState private var invalidFolder = false

    private var choice: ProjectEditChoice? {
        guard let folder else { return nil }
        let value = ProjectEditChoice(run: run, binding: binding, device: device, folder: folder, items: files.map(\.input))
        let count = value.items.filter(\.model).count
        guard count == 0 || count == drafts.count, (try? value.validate()) != nil else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Choose the bound project folder. Only direct children are supported. Use up to 16 files, 64 KiB each and 256 KiB in total."))
            if drafts.isEmpty {
                Text(L10n.text("For model drafts, start a new message with “Suggest file changes: ” and describe the complete files in order. Omit attachments, references and skills. You can also enter text here."))
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.text("Available drafts · \(drafts.count). Assign all in order or enter your own text."))
            }
            Button(L10n.text("Choose project folder…")) { Task { await choose(directory: true) } }
            if let folder {
                Text(verbatim: folder.path).desktopCodeFont().textSelection(.enabled)
                ForEach($files) { $file in
                    Divider()
                    editor($file)
                }
                ViewThatFits(in: .horizontal) {
                    HStack { addButtons }
                    VStack(alignment: .leading) { addButtons }
                }.disabled(files.count >= 16)
                if invalidFolder {
                    Text(L10n.text("Select files directly inside this folder.")).foregroundStyle(DesktopWarning())
                }
                if !files.isEmpty {
                    if choice == nil {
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
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var addButtons: some View {
        Button(L10n.text("Choose existing files…")) { Task { await choose(directory: false) } }
        Button(L10n.text("Add new file")) { files.append(ProposedFile()) }
    }

    @ViewBuilder private func editor(_ file: Binding<ProposedFile>) -> some View {
        let value = file.wrappedValue
        HStack {
            if value.kind == .create {
                TextField(L10n.text("New file name"), text: file.name).desktopInput()
            } else {
                Text(verbatim: ProjectLineDiff.visible(value.name)).desktopCodeFont()
                Spacer()
                Picker(L10n.text("File operation"), selection: file.kind) {
                    ForEach(ProjectEditKind.allCases.filter { $0 != .create }, id: \.self) { kind in
                        Text(kind.reviewTitle).tag(kind)
                    }
                }.labelsHidden().desktopSelectionControl().fixedSize()
            }
            Button {
                files.removeAll { $0.id == value.id }
            } label: {
                Image(systemName: "xmark.circle")
            }.accessibilityLabel(L10n.text("Remove from proposal"))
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
                Text(L10n.text("Complete contents · leaving this blank creates an empty file.")).foregroundStyle(.secondary)
                TextEditor(text: file.text).desktopCodeFont().scrollContentBackground(.hidden)
                    .frame(height: 106).desktopInput(.multiline)
                    .accessibilityLabel(L10n.text("Complete proposed text"))
            }
        }
    }

    private func choose(directory: Bool) async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.allowsMultipleSelection = !directory
        panel.directoryURL = folder
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        guard response == .OK, let first = panel.url else { return }
        invalidFolder = false
        if directory {
            if folder != first { files = [] }
            folder = first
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
