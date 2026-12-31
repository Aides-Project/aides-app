import AppKit
import Foundation
import SwiftUI

struct ChatMarkdownView: View {
    let source: String
    var streaming = false

    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.chatMarkdownJump) private var jump
    @Environment(\.openURL) private var openURL
    @ViewState private var cache = ChatMarkdownCache()
    @ViewState private var returnTo: [String: Int] = [:]
    @Namespace private var documentID

    private var metrics: ChatReadingMetrics { ChatReadingMetrics(typography) }

    static func usesDeferredLayout(_ source: String) -> Bool {
        source.utf8.count > 4_096
    }

    var body: some View {
        if Self.usesDeferredLayout(source) {
            ChatLongMarkdown(source: source, streaming: streaming, render: render)
        } else {
            render(cache.document(for: source, streaming: streaming))
        }
    }

    private func render(_ document: ChatMarkdownDocument) -> some View {
        let notes = source.contains("[^") ? ChatMarkdownNoteIndex(document.sections) : nil
        // Put the navigation ID on the collection entry. A far footnote may
        // not have a mounted child yet when the 49th block enables laziness.
        let namespace = documentID
        let locations = document.sections.indices.lazy.map { ChatMarkdownLocation(document: namespace, section: $0) }
        let sections = ForEach(locations, id: \.self) { location in
            ChatMarkdownRow {
                let index = location.section
                let section = document.sections[index]
                let previous = index > 0 ? document.sections[index - 1].endingRole : nil
                sectionView(section)
                    .chatReadingSection(index)
                    .padding(.top, metrics.spacing(from: previous, to: section.readingRole))
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == "aides-footnote" else {
                            openURL(url)
                            return .handled
                        }
                        guard let jump, let target = notes?.target(for: url, returningTo: returnTo),
                              document.sections.indices.contains(target) else { return .discarded }
                        if url.host == "read" { returnTo[url.lastPathComponent] = index }
                        jump(ChatMarkdownLocation(document: documentID, section: target))
                        return .handled
                    })
            }
        }
        return Group {
            if document.sections.count > 48 {
                LazyVStack(alignment: .leading, spacing: 0) { sections }
            } else {
                VStack(alignment: .leading, spacing: 0) { sections }
            }
        }
        .desktopContentFont()
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: source) { returnTo.removeAll() }
        .chatReadingEdges(first: document.sections.first?.readingRole, last: document.sections.last?.endingRole)
    }

    @ViewBuilder
    private func sectionView(_ section: ChatMarkdownDocument.Section) -> some View {
        switch section {
        case .block(let block):
            ChatMarkdownContainer(block: block, metrics: metrics) {
                blockView(block)
            }
        case .table(let table):
            ChatMarkdownContainer(block: table.container, metrics: metrics) {
                ChatMarkdownTable(table: table, streaming: streaming)
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: ChatMarkdownDocument.Block) -> some View {
        switch block.kind {
        case .header(let level):
            ChatMarkdownInline(source: block.text, streaming: streaming,
                               size: metrics.headingSize(level: level), weight: level >= 5 ? .medium : .semibold,
                               lineHeight: metrics.headingLineHeight(level: level), secondary: level >= 5 || block.quoteDepth > 0)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(AccessibilityHeadingLevel(rawValue: UInt(clamping: level)) ?? .unspecified)
        case .codeBlock(let language):
            ChatCodeView(source: String(block.text.characters), syntax: ChatCodeSyntax(language), streaming: streaming)
        case .thematicBreak:
            Rectangle().fill(palette.edge.color).frame(height: 1).accessibilityHidden(true)
        default:
            ChatMarkdownInline(source: block.text, streaming: streaming, size: metrics.bodySize, weight: .regular,
                               lineHeight: metrics.bodyLineHeight, secondary: block.quoteDepth > 0)
        }
    }
}

/// A lazy stack needs a fixed number of views per navigation ID. Keep the
/// conditional renderer behind a single layout child and defer role lookup,
/// anchor registration and link handling until SwiftUI requests that row.
private struct ChatMarkdownRow<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content() }
    }
}

extension ChatMarkdownDocument.Section {
    var readingRole: ChatReadingRole { role(atStart: true) }
    var endingRole: ChatReadingRole { role(atStart: false) }

    private func role(atStart: Bool) -> ChatReadingRole {
        guard case .block(let block) = self else { return .rich }
        switch block.kind {
        case .header(let level): return .heading(level)
        case .codeBlock: return .rich
        case .thematicBreak: return .separator
        default:
            if block.quoteDepth > 0 { return .rich }
            if atStart ? ChatMathText.startsWithDisplay(block.text) : ChatMathText.endsWithDisplay(block.text) {
                return .rich
            }
            return block.isListItem ? .list(depth: block.listDepth) : .paragraph
        }
    }
}

/// Bound both dimensions. Very wide tables page across the columns of the
/// same row range first. Every page repeats the original formatted header.
struct ChatMarkdownPage {
    let index: Int
    let count: Int
    let rows: [Int]
    let columns: Range<Int>

    init(_ table: ChatMarkdownDocument.Table, index requested: Int) {
        let header = table.rows.first?.isHeader == true ? 1 : 0
        let width = 12
        let across = max(1, (table.columns.count + width - 1) / width)
        let height = min(12, 48 / min(width, max(1, table.columns.count)))
        let down = max(1, (table.rows.count - header + height - 1) / height)
        count = across * down
        index = min(max(0, requested), count - 1)
        let column = (index % across) * width
        let row = header + (index / across) * height
        columns = column..<min(column + width, table.columns.count)
        rows = (header == 1 ? [0] : []) + Array(row..<min(row + height, table.rows.count))
    }
}

struct ChatMarkdownPages<PageView: View>: View {
    let table: ChatMarkdownDocument.Table
    @ViewBuilder let content: (ChatMarkdownPage) -> PageView
    @ViewState private var index = 0

    var body: some View {
        let page = ChatMarkdownPage(table, index: index)
        VStack(alignment: .leading, spacing: 6) {
            content(page)
            if page.count > 1 {
                HStack(spacing: 8) {
                    Button { index = page.index - 1 } label: {
                        Label(L10n.text("Previous page"), systemImage: "chevron.backward")
                    }
                    .disabled(page.index == 0)
                    .accessibilityIdentifier("chat-markdown-previous")
                    Text(verbatim: "\(page.index + 1) / \(page.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button { index = page.index + 1 } label: {
                        Label(L10n.text("Next page"), systemImage: "chevron.forward")
                    }
                    .disabled(page.index + 1 == page.count)
                    .accessibilityIdentifier("chat-markdown-next")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.desktopFlat)
                .desktopUIFont(.callout)
            }
        }
    }
}

/// One entry per message view, never shared across chats or workspaces.
/// Only parsed, unstyled text is cached. Typography and colors remain live.
@MainActor
private final class ChatMarkdownCache {
    private var entry: ChatMarkdownSnapshot?
    private var wasStreaming = false

    func document(for source: String, streaming: Bool) -> ChatMarkdownDocument {
        if let entry, streaming == wasStreaming, entry.source.utf8.elementsEqual(source.utf8) {
            return entry.document
        }
        if streaming, let next = ChatMarkdownSnapshot.parseShort(source, previous: wasStreaming ? entry : nil) {
            entry = next
            wasStreaming = true
            return next.document
        }
        let document = ChatMarkdownDocument(source)
        entry = ChatMarkdownSnapshot(source: source, document: document, prefixBytes: 0, prefixSections: 0)
        wasStreaming = false
        return document
    }
}

struct ChatCopyButton: View {
    let value: () -> String
    let label: String
    let canCopy: @MainActor () -> Bool
    @ViewState private var copied = false

    init(value: @autoclosure @escaping () -> String, label: String, canCopy: @escaping @MainActor () -> Bool = { true }) {
        self.value = value
        self.label = label
        self.canCopy = canCopy
    }

    var body: some View {
        Button {
            guard canCopy() else { return }
            let text = value()
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .desktopUIFont(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(DesktopIconButtonStyle())
        .help(copied ? L10n.text("Copied") : label)
        .accessibilityLabel(copied ? L10n.text("Copied") : label)
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .milliseconds(1400))
                if !Task.isCancelled { copied = false }
            }
        }
    }
}
