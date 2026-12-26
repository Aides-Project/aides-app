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

    var type: UTType {
        switch self {
        case .package: UTType(filenameExtension: rawValue, conformingTo: .data) ?? .data
        case .csv: .commaSeparatedText
        case .png: .png
        }
    }
}

struct ChatCanvasTransfer: View {
    let context: ChatBlockContext
    let document: CanvasDocument
    let frame: CanvasFrame
    let png: () async throws -> Data
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failure: String?

    var body: some View {
        Menu {
            Button(L10n.text("Export picture (PNG)…"), systemImage: "photo") { save(.png) }
            if CanvasTransferData.hasCSV(document, frame: frame) {
                Button(L10n.text("Export current data (CSV)…"), systemImage: "tablecells") { save(.csv) }
            }
            if document.isIndependentExample {
                Button(L10n.text("Export editable canvas…"), systemImage: "square.and.arrow.up") { save(.package) }
            }
            Divider()
            ChatCanvasImportButton(workspace: context.workspace, chat: context.chat)
        } label: {
            if pending != nil { ProgressView().controlSize(.small) }
            else { Image(systemName: "square.and.arrow.up") }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("canvas-transfer")
        .accessibilityLabel(L10n.text("Export or import a canvas"))
        .help(L10n.text("Export or import a canvas"))
        .disabled(pending != nil || !context.isCurrent)
        .alert(L10n.text("Could not export canvas"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button(L10n.text("OK")) { failure = nil } } message: { Text(verbatim: failure ?? "") }
        .onDisappear {
            pending?.cancel()
            pending = nil
            panel?.cancel(nil)
            panel = nil
            failure = nil
        }
    }

    private func save(_ format: CanvasTransferFile.Format) {
        guard pending == nil, context.isCurrent else { return }
        pending = Task {
            defer { if !Task.isCancelled { pending = nil; panel = nil } }
            do {
                let picker = NSSavePanel()
                panel = picker
                picker.nameFieldStringValue = "Canvas." + format.rawValue
                picker.allowedContentTypes = [format.type]
                picker.message = L10n.text("Choose a new file on this Mac. Existing files will be kept.")
                guard await picker.begin() == .OK, let url = picker.url, context.isCurrent else { return }
                try Task.checkCancellation()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let destination = try ArtifactFileDestination(url, format: format.artifact)
                let download = try await context.artifact(for: .export)
                guard download.format == .canvas else { throw CanvasTransferData.Failure.restricted }
                let payload = try await Self.prepare(format, download.data, document, frame)
                let bytes: Data
                if let payload { bytes = payload } else { bytes = try await png() }

                // Rendering or serializing may outlive the grant. Recheck the
                // same immutable artifact immediately before the local write.
                let fresh = try await context.artifact(for: .export)
                guard fresh.format == .canvas, fresh.sha256 == download.sha256, context.isCurrent else {
                    throw CanvasTransferData.Failure.restricted
                }
                try await Self.write(destination, bytes, expires: context.lifetime.expiresAt)
            } catch {
                guard !Task.isCancelled, context.isCurrent else { return }
                if case ArtifactFileDestination.Failure.destination = error {
                    failure = L10n.text("Check the folder and choose a new filename.")
                } else {
                    failure = L10n.text("Check export access and the current data. For a 3D picture, start the scene first.")
                }
            }
        }
    }

    nonisolated private static func prepare(_ format: CanvasTransferFile.Format, _ bytes: Data,
                                            _ document: CanvasDocument, _ frame: CanvasFrame) async throws -> Data? {
        try Task.checkCancellation()
        guard try CanvasDocument.decode(bytes, validators: .standard) == document else {
            throw CanvasTransferData.Failure.restricted
        }
        switch format {
        case .package: return try CanvasTransferData.package(document, frame: frame)
        case .csv: return try CanvasTransferData.csv(document, frame: frame)
        case .png: return nil
        }
    }

    nonisolated private static func write(_ destination: ArtifactFileDestination,
                                          _ bytes: Data, expires: Date?) async throws {
        try destination.write(bytes, expiresAt: expires)
    }
}

/// A standalone composer entry lets a user reopen a package after deleting
/// the original canvas. No model, existing canvas, or runner is needed.
struct ChatCanvasImportButton: View {
    let workspace: Workspace
    let chat: Chat
    private let close: () -> Void

    init(workspace: Workspace, chat: Chat, close: @escaping () -> Void = {}) {
        self.workspace = workspace
        self.chat = chat
        self.close = close
    }

    var body: some View {
        Button {
            close()
            Task { await choose() }
        } label: {
            Label(L10n.text("Import canvas…"), systemImage: "square.and.arrow.down")
        }
        .buttonStyle(.borderless)
        .disabled(ChatSession(workspace) == nil || chat.archivedAt != nil)
        .accessibilityIdentifier("canvas-import")
    }

    private func choose() async {
        guard let session = ChatSession(workspace), let id = workspace.currentWorkspaceID else { return }
        let revision = workspace.state.revision
        func current() -> Bool {
            session == ChatSession(workspace) && id == workspace.currentWorkspaceID &&
            workspace.state.revision == revision && workspace.state.chats.contains {
                $0.id == chat.id && $0.areaID == chat.areaID && $0.projectID == chat.projectID && $0.archivedAt == nil
            }
        }

        let picker = NSOpenPanel()
        picker.allowedContentTypes = [CanvasTransferFile.Format.package.type]
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.resolvesAliases = false
        picker.message = L10n.text("Choose an editable Aides canvas (.aidescanvas).")
        guard await picker.begin() == .OK, let url = picker.url else { return }
        do {
            guard current() else { throw CancellationError() }
            let document = try await Self.read(url)
            guard current() else { throw CancellationError() }
            let prompt = NSAlert()
            prompt.messageText = L10n.text("Add a copy to this chat?")
            prompt.informativeText = [
                L10n.text("The workspace host will save the canvas and its parameters. It will stay paused until you choose Interact."),
                workspace.workspaceHostLabel, chat.title, document.work.title
            ].joined(separator: "\n")
            prompt.addButton(withTitle: L10n.text("Cancel"))
            prompt.addButton(withTitle: L10n.text("Import canvas"))
            guard prompt.runModal() == .alertSecondButtonReturn else { return }
            guard current() else { throw CancellationError() }
            let result = try await ChatCanvasRevision.importCopy(document, workspace: workspace, chat: chat)
            guard result.workspaceID == id, result.chatID == chat.id, result.reference.revision == 1 else {
                throw CancellationError()
            }
        } catch {
            guard session == ChatSession(workspace), id == workspace.currentWorkspaceID else { return }
            let notice = NSAlert()
            notice.messageText = L10n.text("Could not confirm canvas import")
            notice.informativeText = L10n.text("Check this chat before retrying. Only compatible canvases without linked data can be imported.")
            notice.runModal()
        }
    }

    nonisolated private static func read(_ url: URL) async throws -> CanvasDocument {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try CanvasTransferFile.read(url)
    }
}
