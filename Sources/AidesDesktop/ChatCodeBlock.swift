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

    @Environment(\.selectionContext) private var selection
    @Environment(\.desktopTypography) private var typography
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewState private var highlighted: AttributedString?
    @ViewState private var panel: NSSavePanel?
    @ViewState private var failed = false
    @ViewState private var diagram = false
    @ViewState private var saved = false

    private struct Request: Equatable, Sendable {
        let source: String
        let syntax: ChatCodeSyntax
        let dark: Bool
        let increased: Bool

        @concurrent func render() async -> AttributedString {
            syntax.highlighted(source, dark: dark, contrast: increased)
        }
    }

    var body: some View {
        let preview = source.last?.isNewline == true ? String(source.dropLast()) : source
        let request = streaming ? nil : Request(source: preview, syntax: syntax,
                                                dark: scheme == .dark, increased: contrast == .increased)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text(verbatim: syntax == .plain ? L10n.text("Plain text") : syntax.rawValue)
                    .desktopUIFont(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if !streaming, syntax == .mermaid {
                    Button(diagram ? L10n.text("Hide diagram") : L10n.text("Show diagram")) {
                        diagram.toggle()
                    }
                    .desktopLink().desktopUIFont(.callout)
                }
                ChatCopyButton(value: self.source, label: L10n.text("Copy code"), canCopy: canExport)
                    .accessibilityIdentifier("chat-code-copy")
                Button(action: save) {
                    Label(saved ? ccText("Saved", "已保存") : ccText("Save…", "保存…"),
                          systemImage: saved ? "checkmark" : "square.and.arrow.down")
                        .desktopUIFont(.callout)
                }
                .buttonStyle(.desktopFlat)
                .disabled(panel != nil)
                .accessibilityLabel(L10n.text("Save code as…"))
                .accessibilityIdentifier("chat-code-save")
                .help(L10n.text("Save code as…"))
            }
            .padding(.leading, 14).padding(.trailing, 6)
            .disabled(streaming)
            if failed {
                Text(L10n.text("Could not save the code. Choose a new filename and try again."))
                    .desktopUIFont(.callout).foregroundStyle(.secondary).padding(.horizontal, 14)
            }
            if diagram, syntax == .mermaid, !streaming {
                ChatMermaidView(source: source, canExport: canExport)
            } else {
                // A single huge text view can exceed the lazy timeline's
                // estimated height by tens of thousands of points. Keep the
                // complete selectable source in its own bounded viewport.
                let tall = preview.lazy.filter(\.isNewline).prefix(24).count == 24
                ScrollView(tall ? [.horizontal, .vertical] : [.horizontal]) {
                    let value = streaming ? AttributedString(preview) : highlighted ?? AttributedString(preview)
                    Group {
                        if selection != nil && !streaming { SelectionText(rich: value, style: .code) }
                        else { Text(value) }
                    }
                    .desktopCodeFont()
                    .lineSpacing(typography.codeSize * 0.24)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: tall)
                    .padding(.horizontal, 14)
                }
                .frame(height: tall ? min(360, typography.codeSize * 20) : nil)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.top, 4).padding(.bottom, 12)
        .background(palette.shade.color)
        .clipShape(.rect(cornerRadius: 10))
        .task(id: request) {
            highlighted = nil
            guard let request, syntax != .plain, syntax != .mermaid else { return }
            let value = await request.render()
            if !Task.isCancelled { highlighted = value }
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
        highlighted = nil
        diagram = false
        failed = false
        saved = false
    }

    private func save() {
        guard !streaming, panel == nil, canExport(), let parent = NSApp.keyWindow,
              parent.isVisible, parent.attachedSheet == nil else { return }
        let choice = syntax.exportChoice
        let picker = choice.panel()
        failed = false
        saved = false
        panel = picker
        picker.beginSheetModal(for: parent) { response in
            guard panel === picker else { return }
            panel = nil
            guard response == .OK, let destination = picker.url else { return }
            guard parent.isVisible, canExport(), choice.accepts(destination) else { failed = true; return }
            do { try ChatCodeSnippet.save(source, to: destination); saved = true }
            catch { failed = true }
        }
    }
}
