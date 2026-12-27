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
                Label(saveTitle,
                      systemImage: saved ? "checkmark.circle" : "square.and.arrow.down")
            }
            .buttonStyle(.desktopFlat)
            .help(fileLabel("Save a new copy on this Mac", "在本机另存为新文件"))
            .accessibilityIdentifier("chat-file-save")
            .disabled(pending != nil || !context.isCurrent)
            .alert(fileLabel("Could not save this file", "未能保存文件"), isPresented: $failed) {
                Button(L10n.text("OK")) {}
            } message: {
                Text(fileLabel("Check access, then choose a new filename. Existing files are never replaced.",
                               "请检查访问权限并选择新文件名。不会覆盖已有文件。"))
            }
            .onDisappear {
                pending?.cancel()
                pending = nil
                panel?.cancel(nil)
                panel = nil
            }
        }
    }

    private var saveTitle: String {
        if saved { return fileLabel("Saved on this Mac", "已存到本机") }
        if reportTitle != nil { return fileLabel("Download to this Mac…", "下载到本机…") }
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
        guard pending == nil, context.isCurrent else { return }
        saved = false
        pending = Task {
            defer { if !Task.isCancelled { pending = nil; panel = nil } }
            do {
                let picker = NSSavePanel()
                panel = picker
                picker.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
                let title = reportTitle ?? (format == .csv ? fileLabel("Data", "数据") : "Aides")
                picker.nameFieldStringValue = title + "." + ext
                picker.message = fileLabel("Choose a new file on this Mac. Existing files will be kept.",
                                           "请选择本机的新文件名，已有文件将保留。")
                picker.allowsOtherFileTypes = false
                guard await SourcePanel.present(picker), let url = picker.url, url.isFileURL, context.isCurrent else { return }
                try Task.checkCancellation()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try ChatAttachmentFiles.validate(name: url.lastPathComponent)
                let target = try ArtifactFileDestination(url, format: outputFormat)
                let result: ArtifactDownload
                do {
                    result = try await context.artifact(for: .saveAs)
                    guard result.sha256 == sha256, result.format == format, context.isCurrent else {
                        throw CancellationError()
                    }
                } catch {
                    // A lost grant must dismiss the old preview too. A local
                    // collision or a cancelled picker leaves it untouched.
                    if !Task.isCancelled { unavailable() }
                    throw error
                }
                try await Self.write(result.data, to: target, expires: context.lifetime.expiresAt)
                guard context.isCurrent, !Task.isCancelled else { return }
                saved = true
            } catch {
                if !Task.isCancelled && context.isCurrent { failed = true }
            }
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
