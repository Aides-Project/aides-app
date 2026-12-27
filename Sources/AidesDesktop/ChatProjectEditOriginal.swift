import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The panel chooses a new local text file before any bytes are requested.
/// An export cannot finalize a receipt or change either project version.
struct ChatProjectEditOriginal: View {
    let workspace: Workspace
    let results: ProjectEditResults
    let file: ProjectEditFile
    let refresh: () -> Void
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var saved = false
    @ViewState private var failed = false

    var body: some View {
        if file.status == .unknown, file.directoryPaths == nil,
           [.modify, .delete, .move].contains(file.kind), let deadline = file.expires {
            VStack(alignment: .leading, spacing: 4) {
                if deadline > .now {
                    Button(ccText("Verify and save original as…", "核验并另存原件…"), action: save)
                        .desktopLink().disabled(pending != nil)
                        .accessibilityIdentifier("edit-original")
                    if saved {
                        Label(ccText("Copy saved on this Mac", "副本已存到本机"), systemImage: "checkmark.circle")
                    }
                    Text(ccText("Available for verification until ", "可核对至 ") +
                         deadline.formatted(date: .abbreviated, time: .shortened))
                        .foregroundStyle(DesktopSecondary())
                } else {
                    Text(ccText("Original recovery expired", "原件取回期限已过")).foregroundStyle(DesktopWarning())
                }
                if pending != nil { ProgressView().controlSize(.small) }
                if failed {
                    Text(ccText("Couldn’t save the original", "未能另存原件")).foregroundStyle(DesktopWarning())
                    Text(ccText("Check project access, the original on the target Mac and the new filename. Existing files are kept.",
                                "请核对项目授权、目标设备上的原件和另存文件名。已有文件不会被替换。"))
                    Button(ccText("Check again", "重新核对")) { failed = false; refresh() }.desktopLink()
                }
            }
            .desktopUIFont(.callout).padding(.horizontal, 14).padding(.bottom, 5)
            .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false).accessibilityHidden(true) }
            .preference(key: SettingsBusyKey.self, value: pending != nil)
            .onDisappear { pending?.cancel(); pending = nil }
        }
    }

    private func save() {
        guard pending == nil, let scope = EditReadScope(workspace, run: results.run), scope.matches(results),
              file.status == .unknown, results.files.contains(file), let deadline = file.expires else { return }
        let revision = workspace.state.revision
        func current() -> Bool {
            !Task.isCancelled && deadline > .now && workspace.state.revision == revision &&
                EditReadScope(workspace, run: results.run) == scope
        }
        saved = false
        failed = false
        pending = Task {
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let picker = NSSavePanel()
                picker.nameFieldStringValue = ccText("Original.txt", "原件.txt")
                picker.allowedContentTypes = [.plainText]
                picker.allowsOtherFileTypes = false
                picker.message = ccText("Save a new text copy on this Mac. This won’t change the project or resolve the unknown result.",
                                        "在本机另存新的文本副本。此操作不会修改项目，原操作结果仍待核实。")
                guard let parent = panelOwner.window, await SourcePanel.present(picker, in: parent),
                      panelOwner.window === parent, let url = picker.url, current() else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let destination = try ArtifactFileDestination(url, format: .text)
                let request = ProjectEditOriginalRequest(revision: results.revision, file: file.id,
                                                         binding: results.binding, target: results.target)
                let client = try workspace.authenticated()
                let copy: ProjectEditOriginal = try await client.post(
                    ["tasks", results.run.uuidString, "edit-results", "original"], body: request)
                guard current(), copy.expires <= deadline else { throw CancellationError() }
                try await Self.write(copy, to: destination, request: request, run: results.run)
                if current() { saved = true }
            } catch {
                if current() { failed = true }
            }
        }
    }

    @concurrent private static func write(_ copy: ProjectEditOriginal, to destination: ArtifactFileDestination,
                                          request: ProjectEditOriginalRequest, run: UUID) async throws {
        try destination.writeOriginal(copy, request: request, run: run)
    }
}
