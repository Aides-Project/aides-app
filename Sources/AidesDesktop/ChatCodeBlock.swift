import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ChatCodeSyntax {
    // Only mapped extensions. Do not use the untrusted fence language as a filename.
    var exportChoice: ReadingExport {
        let ext = switch self {
        case .swift: "swift"
        case .python: "py"
        case .js: "js"
        case .ts: "ts"
        case .shell: "sh"
        case .sql: "sql"
        case .json: "json"
        case .html: "html"
        case .css: "css"
        case .yaml: "yaml"
        case .diff: "diff"
        case .mermaid: "mmd"
        case .plain: "txt"
        }
        return ReadingExport(basename:"Code", suffix:ext, scope:ccText("UTF-8 code example (.\(ext))", "UTF-8 代码示例（.\(ext)）"))
    }
}

struct ChatCodeSnippet {
    let source: String
    let syntax: ChatCodeSyntax

    init?(_ block: MessageBlock) {
        guard block.kind == "code", block.artifact == nil, let source = block.text, !source.isEmpty,
              source.utf8.count <= MessagePresentationLimits.maxBytes else { return nil }
        self.source = source
        if let payload = block.payload {
            guard payload.objectValue?.count == 1, let language = payload["language"]?.stringValue,
                  (1...32).contains(language.utf8.count),
                  language.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || [35, 43, 45, 46, 95].contains($0) })
            else { return nil }
            syntax = ChatCodeSyntax(language)
        } else {
            syntax = .plain
        }
    }

    static func save(_ source: String, to destination: URL) throws {
        try PlotExport.write(Data(source.utf8), to: destination)
    }
}

struct ChatCodeBlock: View {
    let context: ChatBlockContext

    var body: some View {
        if let snippet = ChatCodeSnippet(context.block) {
            ChatCodeView(source: snippet.source, syntax: snippet.syntax, streaming: false) {
                context.isCurrent
            }
        } else {
            context.fallback
        }
    }
}

/// Both structured examples and Markdown fences use the same passive reader.
/// In particular no operation, approval, file path or executable is inferred.
struct ChatCodeView: View {
    @Environment(\.desktopPalette) private var palette
    let source: String
    let syntax: ChatCodeSyntax
    let streaming: Bool
    var canExport: @MainActor () -> Bool = { true }

    @Environment(\.desktopTypography) private var typography
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var highlighted: Highlight?
    @ViewState private var measuredHeight: CGFloat?
    private struct Highlight {
        let request: Request
        let value: AttributedString
    }
    @ViewState private var owner = WorkspacePresentation()
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failed = false
    @ViewState private var diagram = false
    @ViewState private var saved = false

    private struct Request: Equatable, Sendable {
        let source: String
        let syntax: ChatCodeSyntax
        let dark: Bool
        let increased: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.dark == rhs.dark && lhs.increased == rhs.increased && lhs.syntax == rhs.syntax
                && lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }

        @concurrent func render() async -> AttributedString {
            syntax.highlighted(source, dark: dark, contrast: increased)
        }
    }

    var body: some View {
        let metrics = ChatReadingMetrics(typography)
        let request = streaming ? nil : Request(source: source, syntax: syntax,
                                                dark: scheme == .dark, increased: contrast == .increased)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(verbatim: syntax == .plain ? L10n.text("Plain text") : syntax.rawValue)
                    .desktopUIFont(.callout).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                Spacer(minLength: 0)
                if !streaming, syntax == .mermaid {
                    Button(diagram ? L10n.text("Hide diagram") : L10n.text("Show diagram")) {
                        diagram.toggle()
                    }
                    .desktopLink().desktopUIFont(.callout).lineLimit(2)
                }
                ChatCopyButton(value: self.source, label: L10n.text("Copy code"), canCopy: canExport)
                    .accessibilityIdentifier("chat-code-copy")
                Button(action: save) {
                    Image(systemName: saved ? "checkmark" : "square.and.arrow.down")
                        .desktopUIFont(.callout).foregroundStyle(.secondary)
                        .frame(width: 28, height: 28).contentShape(.rect)
                }
                .buttonStyle(DesktopIconButtonStyle())
                .disabled(panel != nil)
                .accessibilityLabel(saved ? ccText("Saved", "已保存") : L10n.text("Save code as…"))
                .accessibilityIdentifier("chat-code-save")
                .background { WorkspaceWindowAnchor(owner: owner) }
                .help(L10n.text("Save code as…"))
            }
            .padding(.leading, metrics.codeSize * 1.1).padding(.trailing, 6).padding(.vertical, 4)
            .disabled(streaming)
            Rectangle().fill(palette.edge.color).frame(height: 1).accessibilityHidden(true)
            if failed {
                Text(L10n.text("Could not save the code. Choose a new filename and try again."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary).padding(.horizontal, 14)
            }
            if diagram, syntax == .mermaid, !streaming {
                ChatMermaidView(source: source, canExport: canExport)
            } else {
                // Keep original tabs and terminators in the selectable storage.
                // Wrap visually, including single long lines. Only the code
                // region scrolls when it exceeds the bounded reading height.
                let value = highlighted?.request == request ? highlighted?.value : nil
                let estimate = ChatCodeViewport(source: source, metrics: metrics)
                ScrollView(.vertical) {
                    if streaming {
                        Text(verbatim: source)
                            .desktopCodeFont()
                            .lineSpacing(ChatReadingMetrics.extraLineSpacing(
                                font: .monospacedSystemFont(ofSize: metrics.codeSize, weight: .regular),
                                target: metrics.codeLineHeight
                            ))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                    } else {
                        SelectionText(rich: value ?? AttributedString(source), style: .code, canCopy: canExport)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: estimate.height(measured: measuredHeight))
                .padding(.horizontal, metrics.codeSize * 1.1)
                .padding(.vertical, metrics.codeSize)
            }
        }
        .background(palette.shade.color.opacity(0.62))
        .clipShape(.rect(cornerRadius: 12))
        .task(id: request) {
            highlighted = nil
            guard let request, syntax != .plain, syntax != .mermaid else { return }
            let value = await request.render()
            if !Task.isCancelled { highlighted = Highlight(request: request, value: value) }
        }
        .onChange(of: source) { reset() }
        .onChange(of: streaming) { reset() }
        .onChange(of: syntax) { reset() }
        .onDisappear { reset() }
    }

    private func reset() {
        let picker = panel
        panel = nil
        picker?.cancel(nil)
        diagram = false
        failed = false
        saved = false
    }

    private func save() {
        guard !streaming, panel == nil, canExport(), let parent = owner.window,
              parent.isVisible, parent.attachedSheet == nil else { return }
        let choice = syntax.exportChoice
        let picker = choice.panel()
        failed = false
        saved = false
        panel = picker
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, owner.window === parent, let destination = picker.url else { return }
            guard parent.isVisible, canExport(), choice.accepts(destination) else { failed = true; return }
            do { try ChatCodeSnippet.save(source, to: destination); saved = true }
            catch { failed = true }
        }
    }
}

struct ChatCodeViewport {
    let initial: CGFloat
    let limit: CGFloat

    init(source: String, metrics: ChatReadingMetrics) {
        limit = min(360, ceil(metrics.codeLineHeight * 16))
        let breaks = source.lazy.filter(\.isNewline).prefix(16).count
        initial = ceil(metrics.codeLineHeight * CGFloat(breaks + 1))
    }

    func height(measured: CGFloat?) -> CGFloat {
        min(limit, measured.flatMap { $0.isFinite && $0 > 0 ? ceil($0) : nil } ?? initial)
    }
}
