import AidesCore
import SwiftUI
import UniformTypeIdentifiers

/// The only address used for retrieval is the host reference on this block.
/// In older chats a filename alone remains a label, never a locator.
struct ChatFileBlock: View {
    @Environment(\.desktopPalette) private var palette
    let context: ChatBlockContext
    @ViewState private var loaded: Loaded?
    @ViewState private var preview = false
    @ViewState private var requested = false
    @ViewState private var failed = false
    @ViewState private var attempt = 0
    @ViewState private var reader = false
    @ViewState private var bookmark = DocumentBookmark()

    private struct Loaded {
        let document: ChatDocument
        let report: ChatWeeklyReportFile?
        let sha256: String
        let format: ArtifactFormat
    }

    var body: some View {
        if context.block.artifact != nil, context.block.payload == nil, context.block.text == nil,
           context.isCurrent {
            VStack(alignment: .leading, spacing: 8) {
                if let loaded {
                    HStack(spacing: 10) {
                        Image(systemName: icon(loaded.format)).desktopUIFont(.title2)
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: loaded.document.name)
                                .desktopUIFont(.headline).lineLimit(2).truncationMode(.middle)
                                .help(loaded.document.name)
                            DocumentDetails(document: loaded.document, source: source(loaded))
                        }
                        Spacer(minLength: 0)
                        if !context.isExpanded {
                            Button(requested ? fileLabel("Collapse", "收起") : previewTitle(loaded),
                                   systemImage: requested ? "chevron.up" : "chevron.down") {
                                requested.toggle()
                                if !requested { preview = false }
                            }
                            .buttonStyle(.desktopFlat)
                            .accessibilityIdentifier("chat-file-open")
                        }
                    }
                    SettingsActions { actions(loaded) }
                    if let report = loaded.report {
                        ChatWeeklyReportPreview(context: context, report: report, digest: loaded.sha256, unavailable: clear)
                    }
                    if requested || context.isExpanded {
                        Divider()
                        ZStack(alignment: .topLeading) {
                            if reader { Color.clear.accessibilityHidden(true) }
                            else if !preview { ProgressView().controlSize(.small) }
                            else if let report = loaded.report { ChatWeeklyFileReader(report: report, bookmark: bookmark) }
                            else { ChatDocumentPreview(document: loaded.document, bookmark: bookmark) }
                        }
                        .frame(height: context.isExpanded ? 450 : 225)
                        .task { await open(loaded) }
                        .onDisappear { preview = false }
                    }
                } else if failed {
                    context.fallback
                    Text(fileLabel("Cannot open this file. Check the connection and access. The file may have expired or its format may be unsupported.",
                                   "无法打开此文件。请检查连接和访问权限，文件可能已过期或格式不受支持。"))
                        .foregroundStyle(.secondary)
                    Button(L10n.text("Retry")) { attempt += 1 }.buttonStyle(.desktopFlat)
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(fileLabel("Checking file access…", "正在核验文件权限…"))
                    }
                    .frame(minHeight: 48)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .desktopUIFont(.body)
            .padding(10)
            .background(palette.shade.color, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .privacySensitive()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-file-card")
            .task(id: attempt) { await load() }
            .preference(key: ChatOpenBlockKey.self, value: reader || requested)
            .managementFocusRestore(coveredBy: reader)
            .sheet(isPresented: $reader) {
                if let loaded, context.isCurrent {
                    ChatFileReader(context: context, document: loaded.document, digest: loaded.sha256,
                                   format: loaded.format, bookmark: bookmark, report: loaded.report, unavailable: clear)
                        .managementSheetSize()
                }
            }
            .onDisappear { clear() }
        } else { context.fallback }
    }

    private func previewTitle(_ file: Loaded) -> String {
        file.report == nil ? fileLabel("Preview", "预览") : fileLabel("Preview original", "预览原版")
    }

    @ViewBuilder private func actions(_ file: Loaded) -> some View {
        let title = file.report == nil ? fileLabel("Open in reader", "在阅读器中打开") : fileLabel("Read original", "阅读原版")
        Button(title, systemImage: "macwindow") { reader = true }
            .accessibilityIdentifier("chat-file-reader")
        ChatArtifactSaveButton(context: context, format: file.format, sha256: file.sha256,
                               saveCSVAsText: file.document.saveCSVAsText, reportTitle: file.report?.title,
                               unavailable: clear)
    }

    private func clear() {
        requested = false
        loaded = nil
        preview = false
        reader = false
        bookmark = DocumentBookmark()
        failed = true
    }

    private func open(_ file: Loaded) async {
        do {
            let fresh = try await context.artifact(for: .display)
            try Task.checkCancellation()
            guard context.isCurrent, fresh.sha256 == file.sha256, fresh.format == file.format else {
                throw CancellationError()
            }
            preview = true
        } catch {
            if !Task.isCancelled { clear() }
        }
    }

    private func source(_ file: Loaded) -> String {
        let source: String
        if context.message.role == .user {
            if file.format == .text && file.document.name.lowercased().hasSuffix(".pdf") {
                source = fileLabel("Text from PDF attachment", "PDF 附件的文字快照")
            } else {
                source = fileLabel("Attachment snapshot", "附件快照")
            }
        } else if file.report != nil, let revision = context.block.artifact?.revision {
            source = fileLabel("Version \(revision)", "版本 \(revision)")
        } else {
            source = fileLabel("Workspace result", "工作区结果")
        }
        return source
    }

    private func icon(_ format: ArtifactFormat) -> String {
        switch format {
        case .pdf: "doc.richtext"
        case .csv: "tablecells"
        case .json: "curlybraces"
        default: "doc.text"
        }
    }

    private func load() async {
        guard loaded == nil, context.isVisible else { return }
        failed = false
        do {
            let bytes = try await context.artifact(for: .display)
            let name: String?
            if context.message.role == .user {
                guard let attachment = context.message.attachments?.first(where: {
                    $0.id.uuidString == context.block.id && $0.kind == .file && $0.isImage != true
                }) else { throw ChatAttachmentError.invalid }
                name = attachment.name
            } else { name = nil }
            let report = ChatWeeklyReportFile(bytes, block: context.block, isAssistant: context.message.role == .assistant)
            let title = report?.title ?? (bytes.format == .csv ? fileLabel("Data", "数据") : "Aides")
            let document = try await ChatDocument.from(bytes, attachment: name, title: title)
            try Task.checkCancellation()
            guard context.isCurrent else { return }
            loaded = Loaded(document: document, report: report, sha256: bytes.sha256, format: bytes.format)
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

private struct DocumentDetails: View {
    let document: ChatDocument
    let source: String

    var body: some View {
        SettingsActions {
            Text(verbatim: source)
            Text(verbatim: document.type == "MD" ? fileLabel("Markdown document", "Markdown 文档") : document.type)
            Text(verbatim: Int64(document.size).formatted(.byteCount(style: .file).locale(L10n.locale)))
        }
        .desktopUIFont(.caption)
        .foregroundStyle(DesktopSecondary())
        .accessibilityElement(children: .combine)
    }
}

/// Reauthorize the same revision when the user opens a separate reader.
/// The parent block bounds the sheet's lifetime, including on device switch.
private struct ChatFileReader: View {
    let context: ChatBlockContext
    let document: ChatDocument
    let digest: String
    let format: ArtifactFormat
    let bookmark: DocumentBookmark
    let report: ChatWeeklyReportFile?
    let unavailable: () -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var permitted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReadingHeader(title: document.name, symbol: "doc.text", identifier: "chat-file-reader") { dismiss() }
            if permitted && context.isCurrent {
                ChatArtifactSaveButton(context: context, format: format, sha256: digest,
                                       saveCSVAsText: document.saveCSVAsText, reportTitle: report?.title,
                                       unavailable: unavailable)
                if let report { ChatWeeklyFileReader(report: report, bookmark: bookmark) }
                else { ChatDocumentPreview(document: document, bookmark: bookmark) }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(16)
        .desktopUIFont(.body)
        .onChange(of: context.isCurrent) { if !context.isCurrent { permitted = false; dismiss() } }
        .task {
            do {
                let fresh = try await context.artifact(for: .display)
                try Task.checkCancellation()
                guard context.isCurrent, fresh.sha256 == digest, fresh.format == format else { throw CancellationError() }
                permitted = true
            } catch {
                if !Task.isCancelled { unavailable() }
            }
        }
        .privacySensitive()
    }
}

/// An explicit, independent path for inspecting original documents without
/// widening the bytes attached to a conversation or retaining a local URL.
struct ChatLocalDocumentButton: View {
    let owner: WorkspacePresentation
    var close: () -> Void = {}

    var body: some View {
        Button {
            guard let parent = owner.window else { return }
            close()
            Task { await choose(in: parent) }
        } label: {
            Label(fileLabel("Preview a local document…", "预览本机文档…"), systemImage: "doc.text.magnifyingglass")
        }
        .desktopLink()
        .accessibilityIdentifier("chat-document-local")
    }

    private func choose(in parent: NSWindow) async {
        guard owner.window === parent, parent.isVisible, parent.attachedSheet == nil else { return }
        let picker = NSOpenPanel()
        picker.allowsOtherFileTypes = false
        picker.canCreateDirectories = false
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.resolvesAliases = false
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = ["pdf", "docx", "xlsx", "pptx", "md", "markdown", "txt", "json", "csv"].compactMap {
            UTType(filenameExtension: $0)
        }
        picker.message = fileLabel("Only on this Mac. Nothing is attached, sent to the workspace or shared with a model.",
                                   "仅在本机查看。不会作为附件发送，不会传给工作区或模型。")
        guard await picker.beginSheetModal(for: parent) == .OK, owner.window === parent,
              parent.isVisible, picker.urls.count == 1,
              let url = picker.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let document = try await ChatDocument.local(url)
            guard !Task.isCancelled, owner.window === parent, parent.isVisible, parent.attachedSheet == nil else { return }
            let limit = ManagementLayout.preferred(parent)
            let panel = NSPanel(contentRect: NSRect(origin: .zero, size: limit),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.minSize = NSSize(width: min(300, limit.width), height: min(260, limit.height))
            panel.title = fileLabel("Local preview", "本机预览")
            let body = VStack(alignment: .leading, spacing: 12) {
                ReadingHeader(title: document.name, symbol: "doc.text", identifier: "chat-document")
                    { [weak parent, weak panel] in
                        if let panel, let parent, panel.sheetParent === parent { parent.endSheet(panel) }
                    }
                DocumentDetails(document: document, source: fileLabel("Only on this Mac", "仅本机"))
                ChatDocumentPreview(document: document)
            }
            .padding(16)
            .desktopUIFont(.body)
            .desktopWindowStyle()
            .accessibilityIdentifier("chat-document-reader")
            let host = NSHostingView(rootView: body)
            host.sizingOptions = []
            panel.contentView = host
            await parent.beginSheet(panel)
            panel.contentView = nil
        } catch {
            guard !Task.isCancelled, owner.window === parent, parent.isVisible, parent.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = fileLabel("Cannot preview this file.", "无法预览此文件。")
            alert.informativeText = fileLabel("Choose a regular PDF or Office file up to 8 MiB, or a UTF-8 text file up to 2 MiB.",
                                              "请选择 8 MiB 以内的普通 PDF 或 Office 文件，或 2 MiB 以内的 UTF-8 文本文件。")
            await alert.beginSheetModal(for: parent)
        }
    }
}
