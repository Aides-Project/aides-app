import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

private extension CanvasTransferFile.Format {
    var artifact: ArtifactFormat {
        switch self {
        case .package: .canvas
        case .png: .png
        case .csv: .csv
        }
    }

    var choice: ReadingExport {
        let scope = switch self {
        case .package: L10n.text("Editable canvas and current parameters")
        case .png: canvasLabel("Canvas image (PNG)", "画布图片（PNG）")
        case .csv: canvasLabel("Current canvas data (CSV)", "当前画布数据（CSV）")
        }
        return ReadingExport(basename: "Canvas", suffix: rawValue, scope: scope)
    }
}

struct ChatCanvasTransfer: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let frame: CanvasFrame
    let imageReady: Bool
    @Binding var savedFile: String?
    let png: () async throws -> Data
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failure: WorkspaceNotice?

    var body: some View {
        let forecast = WeeklyCanvasPlan(document: document) != nil
        let title = forecast ? L10n.text("Export") : L10n.text("Export or import a canvas")
        DesktopActionMenu {
            Button(imageReady ? L10n.text("Export picture (PNG)…") :
                       canvasLabel("Load the 3D scene to export PNG", "载入三维场景后可导出 PNG"),
                   systemImage: "photo") { save(.png) }.disabled(!imageReady)
            if CanvasTransferData.hasCSV(document, frame: frame) {
                Button(L10n.text("Export current data (CSV)…"), systemImage: "tablecells") { save(.csv) }
            }
            if document.isIndependentExample {
                Button(L10n.text("Export editable canvas…"), systemImage: "square.and.arrow.up") { save(.package) }
            }
            if !forecast {
                Divider()
                ChatCanvasImportButton(workspace: context.workspace, chat: context.chat, owner: owner)
            }
        } label: {
            if pending != nil { ProgressView().controlSize(.small) }
            else { Text(forecast ? title : canvasLabel("Export / Import", "导出与导入")) }
        }
        .background { WorkspaceWindowAnchor(owner: owner) }
        .accessibilityIdentifier("canvas-transfer")
        .accessibilityLabel(title)
        .help(title)
        .disabled(pending != nil || !context.isCurrent)
        .managementFocusRestore(coveredBy: failure != nil)
        .sheet(item: $failure) { notice in
            WorkspaceInformationSheet(message: L10n.text("Could not export canvas") + "\n" + notice.message)
        }
        .onDisappear {
            pending?.cancel()
            pending = nil
            panel?.cancel(nil)
            panel = nil
            failure = nil
        }
    }

    private func save(_ format: CanvasTransferFile.Format) {
        guard pending == nil, context.isCurrent, (format != .png || imageReady), let parent = owner.window,
              parent.isVisible, parent.attachedSheet == nil else { return }
        savedFile = nil
        pending = Task {
            defer { if !Task.isCancelled { pending = nil; panel = nil } }
            do {
                guard owner.window === parent, parent.isVisible, parent.attachedSheet == nil, context.isCurrent else { return }
                let choice = format.choice
                let picker = choice.panel()
                panel = picker
                guard await picker.beginSheetModal(for: parent) == .OK, let url = picker.url,
                      owner.window === parent, parent.isVisible, context.isCurrent else { return }
                guard choice.accepts(url) else { throw ArtifactFileDestination.Failure.destination }
                try Task.checkCancellation()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let destination = try ArtifactFileDestination(url, format: format.artifact)
                try await CanvasTransferFile.export(format, to: destination, document: document, frame: frame,
                                                    authorize: context.artifact(for:), png: png) {
                    guard context.isCurrent else { throw CancellationError() }
                    return context.lifetime.expiresAt
                }
                if context.isCurrent, !Task.isCancelled { savedFile = url.lastPathComponent }
            } catch {
                guard !Task.isCancelled, context.isCurrent else { return }
                if case ArtifactFileDestination.Failure.destination = error {
                    failure = WorkspaceNotice(message: L10n.text("Check the folder and choose a new filename."))
                } else {
                    failure = WorkspaceNotice(message:
                        L10n.text("Check export access and the current data. For a 3D picture, start the scene first."))
                }
            }
        }
    }
}

/// A standalone composer entry lets a user reopen a package after deleting
/// the original canvas. No model, existing canvas, or runner is needed.
struct ChatCanvasImportButton: View {
    let workspace: Workspace
    let chat: Chat
    private let owner: WorkspacePresentation
    private let close: (() -> Void)?

    init(workspace: Workspace, chat: Chat, owner: WorkspacePresentation, close: (() -> Void)? = nil) {
        self.workspace = workspace
        self.chat = chat
        self.owner = owner
        self.close = close
    }

    var body: some View {
        if close == nil {
            command
        } else {
            command.desktopLink()
        }
    }

    private var command: some View {
        Button {
            guard let parent = owner.window else { return }
            close?()
            Task { await choose(in: parent) }
        } label: {
            Label(L10n.text("Import canvas…"), systemImage: "square.and.arrow.down")
        }
        .disabled(ChatSession(workspace) == nil || chat.archivedAt != nil)
        .accessibilityIdentifier("canvas-import")
    }

    private func choose(in parent: NSWindow) async {
        guard let session = ChatSession(workspace), let id = workspace.currentWorkspaceID,
              owner.window === parent, parent.isVisible, parent.attachedSheet == nil else { return }
        let host = workspace.files.board.host
        let revision = workspace.state.revision
        func current() -> Bool {
            owner.window === parent && parent.isVisible && host == workspace.files.board.host &&
            session == ChatSession(workspace) && id == workspace.currentWorkspaceID &&
            workspace.state.revision == revision && workspace.state.chats.contains {
                $0.id == chat.id && $0.areaID == chat.areaID && $0.projectID == chat.projectID && $0.archivedAt == nil
            }
        }

        let picker = NSOpenPanel()
        picker.allowedContentTypes = [CanvasTransferFile.Format.package.choice.type]
        picker.allowsOtherFileTypes = false
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.resolvesAliases = false
        picker.message = L10n.text("Choose an editable Aides canvas (.aidescanvas).")
        guard await picker.beginSheetModal(for: parent) == .OK, picker.urls.count == 1,
              let url = picker.url else { return }
        var submitted = false
        do {
            guard current() else { throw CancellationError() }
            let document = try await Self.read(url)
            guard current() else { throw CancellationError() }
            guard parent.attachedSheet == nil else { return }
            let prompt = NSAlert()
            prompt.messageText = L10n.text("Add a copy to this chat?")
            prompt.informativeText = [
                L10n.text("The workspace host will save the canvas and its parameters. It will stay paused until you choose Interact."),
                workspace.workspaceHostLabel,
                canvasLabel("Target chat", "目标聊天") + "  " + chat.title,
                canvasLabel("Canvas name", "画布名称") + "  " + document.work.title
            ].joined(separator: "\n")
            prompt.addButton(withTitle: L10n.text("Cancel")).keyEquivalent = "\r"
            prompt.addButton(withTitle: L10n.text("Import canvas")).keyEquivalent = ""
            guard await prompt.beginSheetModal(for: parent) == .alertSecondButtonReturn else { return }
            guard current() else { throw CancellationError() }
            submitted = true
            let result = try await ChatCanvasRevision.importCopy(document, workspace: workspace, chat: chat)
            guard result.workspaceID == id, result.chatID == chat.id, result.reference.revision == 1 else {
                throw CancellationError()
            }
        } catch {
            guard owner.window === parent, parent.isVisible, parent.attachedSheet == nil,
                  session == ChatSession(workspace), id == workspace.currentWorkspaceID else { return }
            let title: String
            let detail: String
            if submitted {
                title = L10n.text("Could not confirm canvas import")
                detail = L10n.text("Check this chat before retrying. Only compatible canvases without linked data can be imported.")
            } else {
                title = L10n.text("Could not read this canvas")
                detail = current()
                    ? L10n.text("Choose a compatible .aidescanvas file without linked data. Nothing was imported.")
                    : L10n.text("The target changed. Open the chat and try again.")
            }
            await SourcePanel.showInformation(title, detail: detail, in: parent)
        }
    }

    nonisolated private static func read(_ url: URL) async throws -> CanvasDocument {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try CanvasTransferFile.read(url)
    }
}
