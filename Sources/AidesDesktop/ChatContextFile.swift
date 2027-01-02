import AidesCore
import CryptoKit
import SwiftUI

struct ChatContextFileTarget: Identifiable {
    let owner: ChatMenuTarget
    let id = UUID()
}

private enum ContextNotice: String {
    case unavailable, denied, changed, disconnected

    init(_ error: Error) {
        switch error {
        case ServerError.response(401, _), ServerError.response(403, _): self = .denied
        case ServerError.response(404, _), ServerError.response(426, _): self = .unavailable
        case ServerError.response(409, _), ServerError.invalidResponse: self = .changed
        default: self = .disconnected
        }
    }

    var text: String {
        switch self {
        case .unavailable: L10n.text("Update the host to view the current chat context.")
        case .denied: L10n.text("Access to this context is no longer available.")
        case .changed: L10n.text("The context has changed. Try again.")
        case .disconnected: L10n.text("Can’t reach the host. Check the connection and try again.")
        }
    }
}

struct ChatContextFileSheet: View {
    let workspace: Workspace
    let target: ChatContextFileTarget
    let current: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.desktopTypography) private var typography
    @ViewState private var retry = 0
    @ViewState private var loaded: Result?
    @ViewState private var reader = ContextText.Coordinator()

    private struct Read: Equatable {
        let connection: Int
        let retry: Int
    }

    private struct Result {
        let id = UUID()
        let read: Read
        let epoch: Int
        var sections: [ChatCurrentContext.Section] = []
        var first: ChatCurrentContext?
        var notice: ContextNotice?
    }

    private var read: Read? {
        guard current, target.owner.current(in: workspace) else { return nil }
        return Read(connection: workspace.connectionRevision, retry: retry)
    }

    var body: some View {
        let request = read
        let result = loaded?.read == request && loaded?.epoch == workspace.state.revision ? loaded : nil
        VStack(spacing: 12) {
            ReadingHeader(title: L10n.text("Chat context"), identifier: "context-file", close: close)
            ZStack(alignment: .topLeading) {
                ContextText(reader: reader, id: result?.id, sections: result?.sections ?? [],
                            pending: request != nil && result == nil)
                    .frame(maxWidth: ChatReadingMetrics(typography).columnWidth, maxHeight: .infinity)
                if let notice = result?.notice {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: notice.text).accessibilityIdentifier("context-file-" + notice.rawValue)
                        if notice == .changed || notice == .disconnected {
                            Button(L10n.text("Try again")) { retry += 1 }
                                .accessibilityIdentifier("context-file-retry")
                        }
                    }
                } else if result?.sections.isEmpty == true {
                    Text(L10n.text("This chat has no saved context.")).accessibilityIdentifier("context-file-empty")
                } else if result == nil && request != nil {
                    ProgressView(L10n.text("Loading…")).controlSize(.small)
                }
            }
            .desktopUIFont(.body)
        }
        .padding(20)
        .frame(minWidth: 354, idealWidth: 600, maxWidth: .infinity,
               minHeight: 340, idealHeight: 640, maxHeight: .infinity)
        .privacySensitive()
        .onChange(of: workspace.state.revision) {
            if let loaded, loaded.epoch != workspace.state.revision { retry += 1 }
        }
        .task(id: request) {
            let previous = loaded
            loaded = nil
            guard let request else { close(); return }
            await load(request, previous: previous)
        }
        .onDisappear { reader.retire(); loaded = nil }
    }

    private func close() {
        reader.retire()
        loaded = nil
        dismiss()
    }

    /// The server authorizes each page. A change elsewhere in the workspace
    /// hides the display, but must not cancel an in-flight long document.
    private func load(_ request: Read, previous: Result?) async {
        let owner = target.owner
        let started = workspace.state.revision
        var epoch = started
        // The binding detects a change while reading. Viewing saved text
        // does not select, authorize or require an available model.
        let model = owner.model
        do {
            let client = try workspace.authenticated()
            func fetch(_ number: Int, matching first: ChatCurrentContext? = nil) async throws -> ChatCurrentContext {
                guard !Task.isCancelled, !reader.retired, read == request else { throw CancellationError() }
                var query = [URLQueryItem(name: "model", value: model?.uuidString ?? "none")]
                if let first {
                    query.append(.init(name: "revision", value: first.revision.uuidString))
                    query.append(.init(name: "page", value: String(number)))
                }
                let page: ChatCurrentContext = try await client.get(
                    ["threads", owner.chat.uuidString, "current-context"], query: query)
                guard !Task.isCancelled, !reader.retired, read == request else { throw CancellationError() }
                guard page.format == ChatCurrentContext.version, page.workspaceID == owner.workspace,
                      page.chatID == owner.chat, page.modelID == model, page.page == number,
                      page.pageCount > number, first.map({
                          $0.revision == page.revision && $0.pageCount == page.pageCount
                      }) ?? true else { throw ServerError.invalidResponse }
                return page
            }

            let first = try await fetch(0)
            let sections: [ChatCurrentContext.Section]
            if let previous, previous.first == first, previous.read.connection == request.connection {
                // A fresh host read just confirmed the exact same authorized
                // document. No need to transfer the remaining pages again.
                sections = previous.sections
            } else {
                var pages = [first]
                for page in 1..<first.pageCount {
                    pages.append(try await fetch(page, matching: first))
                }
                guard let joined = try? ChatCurrentContext.joined(pages) else { throw ServerError.invalidResponse }
                sections = joined
            }
            while epoch != workspace.state.revision {
                epoch = workspace.state.revision
                let checked = try await fetch(0, matching: first)
                guard checked == first else { throw ServerError.invalidResponse }
            }
            loaded = Result(read: request, epoch: epoch, sections: sections, first: first)
        } catch {
            guard !Task.isCancelled, !reader.retired, read == request else { return }
            // A change during the last response can invalidate the check
            // itself. Compare against the start of this entire transfer.
            if started != workspace.state.revision, case ServerError.response(409, _) = error {
                retry += 1
            } else {
                loaded = Result(read: request, epoch: workspace.state.revision, notice: ContextNotice(error))
            }
        }
    }
}

/// Keep the reading position across revalidation without retaining the old
/// contents. A matching prefix restores selection only in the newly allowed text.
private struct ContextText: NSViewRepresentable {
    let reader: Coordinator
    let id: UUID?
    let sections: [ChatCurrentContext.Section]
    let pending: Bool
    @Environment(\.desktopTypography) private var type
    @Environment(\.layoutDirection) private var direction
    @Environment(\.locale) private var locale

    @MainActor final class Coordinator {
        var position: Position?
        var rendered: Style?
        weak var scroll: NSScrollView?
        private(set) var retired = false

        // SwiftUI can retain a dismissed sheet. Do not wait for the native
        // view to be dismantled to remove its text and selection.
        func retire() {
            retired = true
            position = nil
            rendered = nil
            if let scroll { ContextText.clear(scroll) }
        }
    }

    struct Style: Equatable {
        let id: UUID?
        let type: DesktopTypography
        let direction: LayoutDirection
        let locale: Locale
    }

    @MainActor struct Position {
        let origin: NSPoint
        let selection: NSRange
        let length: Int
        let fingerprint: SHA256.Digest

        init(_ text: NSTextView, in scroll: NSScrollView) {
            origin = scroll.contentView.bounds.origin
            selection = text.selectedRange()
            let bytes = Data(text.string.utf8)
            length = bytes.count
            fingerprint = SHA256.hash(data: bytes)
        }

        func apply(to text: NSTextView, in scroll: NSScrollView) {
            let prefix = Data(text.string.utf8.prefix(length))
            guard prefix.count == length, SHA256.hash(data: prefix) == fingerprint,
                  NSMaxRange(selection) <= text.string.utf16.count else { return }
            text.setSelectedRange(selection)
            if let container = text.textContainer {
                text.layoutManager?.ensureLayout(forBoundingRect: .init(origin: origin, size: scroll.contentSize),
                                                 in: container)
            }
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    func makeCoordinator() -> Coordinator { reader }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        context.coordinator.scroll = scroll
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        // Use the same layout engine on first display and when restoring
        // the reading position with NSLayoutManager after an append.
        let text = NSTextView(usingTextLayoutManager: false)
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.setAccessibilityIdentifier("context-file-text")
        text.isEditable = false
        text.isSelectable = true
        text.allowsUndo = false
        text.drawsBackground = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.writingToolsBehavior = .none
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        scroll.documentView = text
        // Installing into SwiftUI's initially zero-height clip view can
        // otherwise place the first line above the scroll origin.
        text.setFrameOrigin(.zero)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        let state = context.coordinator
        let style = Style(id: id, type: type, direction: direction, locale: locale)
        if state.retired || sections.isEmpty {
            if pending, state.rendered != nil { state.position = Position(text, in: scroll) }
            if !pending { state.position = nil }
            state.rendered = nil
            Self.clear(scroll, checking: pending && !state.retired)
            return
        }
        guard state.rendered != style else { return }
        let previous = state.position ?? (state.rendered == nil ? nil : Position(text, in: scroll))
        state.position = nil
        state.rendered = style
        text.textStorage?.setAttributedString(contents())
        text.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.isHidden = false
        scroll.contentView.scroll(to: .zero)
        previous?.apply(to: text, in: scroll)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        clear(scroll)
        coordinator.position = nil
    }

    private static func clear(_ scroll: NSScrollView, checking: Bool = false) {
        // Clear the storage immediately. Keep the empty view attached to the
        // responder chain during revalidation so keyboard copying still works.
        scroll.isHidden = !checking
        guard let text = scroll.documentView as? NSTextView else { return }
        text.setSelectedRange(NSRange(location: 0, length: 0))
        text.string = ""
    }

    private func contents() -> NSAttributedString {
        let output = NSMutableAttributedString()
        let metrics = ChatReadingMetrics(type)
        let label = NSMutableParagraphStyle()
        label.alignment = direction == .rightToLeft ? .right : .left
        label.paragraphSpacing = 3
        let roleFont = NSFont.systemFont(ofSize: min(type.uiSize, max(13, type.uiSize * 0.85)), weight: .medium)
        let font = NSFont.systemFont(ofSize: type.contentSize)
        let body = NSMutableParagraphStyle()
        body.lineSpacing = ChatReadingMetrics.extraLineSpacing(font: font, target: metrics.bodyLineHeight)
        var last: MessageRole?
        for section in sections {
            let heading = section.role == nil || section.role != last
            if output.length > 0 {
                output.append(NSAttributedString(string: "\n", attributes:
                    output.attributes(at: output.length - 1, effectiveRange: nil)))
            }
            if heading {
                let name = switch section.role {
                case .user: L10n.text("You")
                case .assistant: L10n.text("Assistant")
                default: L10n.text("Model summary")
                }
                label.paragraphSpacingBefore = output.length > 0 ? 12 : 0
                output.append(NSAttributedString(string: name + "\n", attributes: [
                    .font: roleFont,
                    .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: label.copy()
                ]))
            }
            let start = output.length
            output.append(NSAttributedString(string: section.text, attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor, .paragraphStyle: body
            ]))
            if !heading, start < output.length {
                let gap = NSMutableParagraphStyle()
                gap.lineSpacing = body.lineSpacing
                gap.paragraphSpacingBefore = 12
                output.addAttribute(.paragraphStyle, value: gap, range: (output.string as NSString)
                    .paragraphRange(for: NSRange(location: start, length: 0)))
            }
            last = section.role
        }
        return output
    }
}
