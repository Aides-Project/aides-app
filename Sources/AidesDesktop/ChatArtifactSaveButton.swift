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
                Label(fileLabel("Possible formulas or unsupported CSV layout. Save as plain text to keep formulas inactive.",
                                "CSV 可能含公式或不受支持的格式。将存为纯文本，避免激活公式。"),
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
            .help(fileLabel("Save a new copy on this Mac", "在本机另存为新文件"))
            .accessibilityIdentifier(weeklyExport == nil ? "chat-file-save" : "chat-weekly-export")
            .background { WorkspaceWindowAnchor(owner: owner) }
            .disabled(pending != nil || !canSave)
            .managementFocusRestore(coveredBy: failed)
            .sheet(isPresented: $failed) {
                WorkspaceInformationSheet(message: fileLabel("Could not save this file", "未能保存文件") + "\n" +
                    fileLabel("Check access, then choose a new filename. Existing files are never replaced.",
                              "请检查访问权限并选择新文件名。不会覆盖已有文件。"))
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
        if weeklyExport != nil { return fileLabel("Export preview…", "导出预览…") }
        if saved { return fileLabel("Saved on this Mac", "已存到本机") }
        if reportTitle != nil { return fileLabel("Download original…", "下载原版…") }
        if format == .csv && saveCSVAsText { return fileLabel("Save as text on this Mac…", "存为本机文本…") }
        return fileLabel("Save to this Mac…", "存到本机…")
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
                let title = reportTitle ?? (format == .csv ? fileLabel("Data", "数据") : "Aides")
                if weeklyExport != nil {
                    picker.nameFieldStringValue = title + fileLabel(" - Preview.", " - 预览.") + ext
                    picker.prompt = fileLabel("Export", "导出")
                    picker.message = fileLabel(
                        "Save this preview as a separate workspace version and download it to this Mac. Existing files will be kept.",
                        "将此预览保存为独立的工作区版本，并下载到这台 Mac。已有文件将保留。")
                } else {
                    picker.nameFieldStringValue = title + "." + ext
                    picker.message = fileLabel("Choose a new file on this Mac. Existing files will be kept.",
                                               "请选择本机的新文件名，已有文件将保留。")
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

func fileLabel(_ english: String, _ chinese: String) -> String {
    DesktopLocalization.shared.language.resolved == .simplifiedChinese ? chinese : english
}
