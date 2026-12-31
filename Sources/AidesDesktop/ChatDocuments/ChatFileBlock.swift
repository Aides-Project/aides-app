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
                            Button(requested ? L10n.text("Collapse") : previewTitle(loaded),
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
                    Text(L10n.text("Cannot open this file. Check the connection and access. The file may have expired or its format may be unsupported."))
                        .foregroundStyle(.secondary)
                    Button(L10n.text("Retry")) { attempt += 1 }.buttonStyle(.desktopFlat)
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(L10n.text("Checking file access…"))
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
        file.report == nil ? L10n.text("Preview") : L10n.text("Preview original")
    }

    @ViewBuilder private func actions(_ file: Loaded) -> some View {
        let title = file.report == nil ? L10n.text("Open in reader") : L10n.text("Read original")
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
                source = L10n.text("Text from PDF attachment")
            } else {
                source = L10n.text("Attachment snapshot")
            }
        } else if file.report != nil, let revision = context.block.artifact?.revision {
            source = L10n.text("Version \(revision)")
        } else {
            source = L10n.text("Workspace result")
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
            let title = report?.title ?? (bytes.format == .csv ? L10n.text("Data", id: "chatArtifactSaveButton.data") : "Aides")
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
            Text(verbatim: document.type == "MD" ? L10n.text("Markdown document") : document.type)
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
    @ViewState private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ReadingHeader(title: document.name, symbol: "doc.text", identifier: "chat-file-reader", busy: saving) { dismiss() }
            if permitted && context.isCurrent {
                ChatArtifactSaveButton(context: context, format: format, sha256: digest,
                                       saveCSVAsText: document.saveCSVAsText, reportTitle: report?.title,
                                       unavailable: unavailable, saving: $saving)
                if let report { ChatWeeklyFileReader(report: report, bookmark: bookmark) }
                else { ChatDocumentPreview(document: document, bookmark: bookmark) }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(16)
        .desktopUIFont(.body)
        .interactiveDismissDisabled(saving)
        .modalBackdropDismiss(disabled: saving)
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
            Label(L10n.text("Preview a local document…"), systemImage: "doc.text.magnifyingglass")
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
        picker.message = L10n.text("Only on this Mac. Nothing is attached, sent to the workspace or shared with a model.")
        guard await picker.beginSheetModal(for: parent) == .OK, owner.window === parent,
              parent.isVisible, picker.urls.count == 1,
              let url = picker.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let document = try await ChatDocument.local(url)
            guard !Task.isCancelled, owner.window === parent, parent.isVisible, parent.attachedSheet == nil else { return }
            await Self.preview(document, in: parent)
        } catch {
            guard owner.window === parent else { return }
            await SourcePanel.showInformation(
                L10n.text("Cannot preview this file."),
                detail: L10n.text("Choose a regular PDF or Office file up to 8 MiB, or a UTF-8 text file up to 2 MiB."),
                in: parent)
        }
    }

    static func preview(_ document: ChatDocument, in parent: NSWindow) async {
        guard !Task.isCancelled, parent.isVisible, parent.attachedSheet == nil else { return }
        let limit = ManagementLayout.preferred(parent)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: limit),
                            styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.minSize = NSSize(width: min(300, limit.width), height: min(260, limit.height))
        panel.title = L10n.text("Local preview")
        await SourcePanel.presentReadOnly(panel, in: parent) { close in
            VStack(alignment: .leading, spacing: 12) {
                ReadingHeader(title: document.name, symbol: "doc.text", identifier: "chat-document", close: close)
                DocumentDetails(document: document, source: L10n.text("Only on this Mac"))
                ChatDocumentPreview(document: document)
            }
            .padding(16)
            .desktopUIFont(.body)
            .accessibilityIdentifier("chat-document-reader")
        }
    }
}
