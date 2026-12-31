import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Only bytes reauthorized for Save As may cross into a user-selected path.
/// In particular, the display lease and the suggested name grant no file access.
struct ChatArtifactSaveButton: View {
    let context: ChatBlockContext
    let format: ArtifactFormat
    let sha256: String
    var saveCSVAsText = false
    var reportTitle: String?
    var unavailable: () -> Void = {}
    var weeklyExport: ChatWeeklyExport?
    var exported: (Int) -> Void = { _ in }
    var saving: Binding<Bool> = .constant(false)

    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var pending: Task<Void, Never>?
    @ViewState private var saved = false
    @ViewState private var failed = false

    var body: some View {
        if let ext = Self.suffix(for: outputFormat) {
            if format == .csv && saveCSVAsText {
                Label(L10n.text("Possible formulas or unsupported CSV layout. Save as plain text to keep formulas inactive."),
                      systemImage: "exclamationmark.triangle")
                    .desktopUIFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                save(ext)
            } label: {
                if pending != nil {
                    ProgressView().controlSize(.small).accessibilityLabel(saveTitle)
                } else {
                    Label(saveTitle, systemImage: saved ? "checkmark.circle" : "square.and.arrow.down")
                }
            }
            .buttonStyle(.desktopFlat)
            .help(L10n.text("Save a new copy on this Mac"))
            .accessibilityIdentifier(weeklyExport == nil ? "chat-file-save" : "chat-weekly-export")
            .background { WorkspaceWindowAnchor(owner: owner) }
            .disabled(pending != nil || !canSave)
            .managementFocusRestore(coveredBy: failed)
            .sheet(isPresented: $failed) {
                WorkspaceInformationSheet(message: L10n.text("Could not save this file") + "\n" +
                    L10n.text("Check access, then choose a new filename. Existing files are never replaced."))
            }
            .onChange(of: weeklyExport?.selection) {
                cancel()
                saved = false
                failed = false
            }
            .onDisappear { cancel() }
            if let reportTitle, format == .markdown, context.chat.projectID != nil, context.chat.archivedAt == nil {
                ChatWeeklyProjectSave(context: context, title: reportTitle, preview: weeklyExport,
                                      download: download)
                    .disabled(pending != nil || !canSave)
            }
        }
    }

    private func cancel() {
        saving.wrappedValue = false
        pending?.cancel()
        pending = nil
        panel?.cancel(nil)
        panel = nil
    }

    private var canSave: Bool {
        context.isCurrent && (weeklyExport?.isCurrent ?? true)
    }

    private var saveTitle: String {
        if weeklyExport != nil { return L10n.text("Export preview…") }
        if saved { return L10n.text("Saved on this Mac", id: "chatArtifactSaveButton.savedOnThisMac") }
        if reportTitle != nil { return L10n.text("Download original…") }
        if format == .csv && saveCSVAsText { return L10n.text("Save as text on this Mac…") }
        return L10n.text("Save to this Mac…")
    }

    private var outputFormat: ArtifactFormat { format == .csv && saveCSVAsText ? .text : format }

    static func suffix(for format: ArtifactFormat) -> String? {
        switch format {
        case .text: "txt"
        case .markdown: "md"
        case .jpeg: "jpg"
        case .pdf, .png, .csv, .json: format.rawValue
        case .canvas, .chart: nil
        }
    }

    private func save(_ ext: String) {
        guard pending == nil, canSave, let parent = owner.window else { return }
        saved = false
        saving.wrappedValue = true
        pending = Task {
            defer {
                if !Task.isCancelled {
                    pending = nil
                    panel = nil
                    saving.wrappedValue = false
                }
            }
            do {
                let picker = NSSavePanel()
                panel = picker
                picker.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
                let title = reportTitle ?? (format == .csv ? L10n.text("Data", id: "chatArtifactSaveButton.data") : "Aides")
                if weeklyExport != nil {
                    picker.nameFieldStringValue = title + L10n.text(" - Preview.") + ext
                    picker.prompt = L10n.text("Export")
                    picker.message = L10n.text("Save this preview as a separate workspace version and download it to this Mac. Existing files will be kept.")
                } else {
                    picker.nameFieldStringValue = title + "." + ext
                    picker.message = L10n.text("Choose a new file on this Mac. Existing files will be kept.", id: "chatArtifactSaveButton.chooseANewFileOnThisMac")
                }
                picker.allowsOtherFileTypes = false
                guard owner.window === parent, await SourcePanel.present(picker, in: parent),
                      owner.window === parent, let url = picker.url, url.isFileURL, canSave else { return }
                try Task.checkCancellation()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let target = try ArtifactFileDestination(url, format: outputFormat)
                let result = try await download()
                let deadline = [context.lifetime.expiresAt, result.expiresAt, weeklyExport?.expiresAt]
                    .compactMap { $0 }.min()
                try await Self.write(result.data, to: target, expires: deadline)
                guard canSave, !Task.isCancelled else { return }
                saved = true
                if weeklyExport != nil { exported(result.access.reference.revision) }
            } catch {
                if !Task.isCancelled && context.isCurrent { failed = true }
            }
        }
    }

    private func download() async throws -> ArtifactDownload {
        do {
            let result: ArtifactDownload
            if let weeklyExport {
                result = try await weeklyExport.download(originalDigest: sha256)
            } else {
                result = try await context.artifact(for: .saveAs)
                guard result.sha256 == sha256 else { throw CancellationError() }
            }
            guard result.format == format, canSave else { throw CancellationError() }
            return result
        } catch {
            // A lost grant must dismiss the old preview too. A local collision
            // or a cancelled picker leaves it untouched.
            if !Task.isCancelled { unavailable() }
            throw error
        }
    }

    @concurrent private static func write(_ data: Data, to target: ArtifactFileDestination,
                                           expires: Date?) async throws {
        try target.write(data, expiresAt: expires)
    }
}
