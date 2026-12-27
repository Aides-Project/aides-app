import AidesCore
import AppKit
import SwiftUI

/// An isolated, read-only AppKit text view gives the native contextual menu
/// the exact UTF-16 selection. No global event monitor or clipboard polling.
struct SelectionText: View {
    enum Style { case body, content, message, code }
    let text: String
    let rich: AttributedString?
    let headingSize: CGFloat?
    let bold: Bool
    var style: Style
    let foreground: Color?
    let emphasis: String?
    var formulas: [Int: ChatInlineFormula] = [:]
    @Environment(\.chatMemoryEntry) private var memory
    @Environment(\.selectionContext) private var context
    @Environment(\.selectionSource) private var source
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @ViewState private var request: SelectionRequest?

    init(_ text: String, style: Style = .body, foreground: Color? = nil, emphasis: String? = nil) {
        self.text = text
        rich = nil
        bold = false
        headingSize = nil
        self.style = style
        self.foreground = foreground
        self.emphasis = emphasis
    }

    init(rich: AttributedString, headingSize: CGFloat? = nil, bold: Bool = false, style: Style = .message,
         formulas: [Int: ChatInlineFormula] = [:]) {
        self.formulas = formulas
        self.rich = rich
        self.text = String(rich.characters)
        self.headingSize = headingSize
        self.bold = bold || headingSize != nil
        self.style = style
        self.foreground = nil
        self.emphasis = nil
    }

    var body: some View {
        let size = switch style {
        case .body: typography.uiSize
        case .content, .message: typography.contentSize
        case .code: typography.codeSize
        }
        let font: NSFont = style == .code ? .monospacedSystemFont(ofSize:size,weight:.regular) :
            .systemFont(ofSize:headingSize ?? size,weight:bold ? .semibold : .regular)
        let baseline = ceil(font.ascender)
        SelectionTextField(text:text,rich:rich,codeSize:typography.codeSize,font:font,spacing:style == .message ? size * 0.30 : 0,
            color:NSColor(foreground ?? palette.text.color), emphasis:emphasis, codeColors:style == .code,
            highlight:NSColor(palette.selection.background), formulas:formulas,
            actions:SelectionMenu(context:context,source:source,present:{ request = $0 },memory:memory))
            .alignmentGuide(.firstTextBaseline) { _ in baseline }
            .managementFocusRestore(coveredBy: request != nil)
            .sheet(item: $request) { SelectionSheet(request: $0).environment(\.chatMemoryEntry, nil) }
            .onChange(of: source) { request = nil }
            .onChange(of:text) { request = nil }
            .onDisappear { request = nil }
    }
}

final class SelectionTextView: NSTextView {
    var actions: SelectionMenu?
    var hasMath = false
    var selectedMathSource: String? {
        guard hasMath, selectedRanges.count == 1, let textStorage else { return nil }
        return ChatMathSelection.expanded(textStorage, selectedRange())
    }

    override func copy(_ sender: Any?) {
        guard let source = selectedMathSource else { super.copy(sender); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let actions, SelectionMenu.excerpt(self) != nil {
            return actions.menu(nil,in:self)
        }
        return super.menu(for:event)
    }
}

private struct SelectionTextField: NSViewRepresentable {
    let text: String
    let rich: AttributedString?
    let codeSize: CGFloat
    let font: NSFont
    let spacing: CGFloat
    let color: NSColor
    let emphasis: String?
    let codeColors: Bool
    let highlight: NSColor
    let formulas: [Int: ChatInlineFormula]
    let actions: SelectionMenu

    func makeNSView(context: Context) -> SelectionTextView {
        let view = SelectionTextView(usingTextLayoutManager:false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.containerSize.height = .greatestFiniteMagnitude
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        return view
    }

    func updateNSView(_ view: SelectionTextView, context: Context) {
        if view.actions?.memory?.fields !== actions.memory?.fields {
            view.actions?.memory?.fields.remove(view)
            actions.memory?.fields.add(view)
        }
        view.actions = actions
        let palette = context.environment.desktopPalette
        view.linkTextAttributes = [.foregroundColor: NSColor(palette.link),
                                   .underlineStyle: NSUnderlineStyle.single.rawValue]
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        let value = NSMutableAttributedString(string:text,attributes:[
            .font:font,.foregroundColor:color,.paragraphStyle:paragraph
        ])
        var replacements: [(NSRange, ChatInlineFormula)] = []
        if let rich {
            var offset = 0
            for run in rich.runs {
                let length = String(rich[run.range].characters).utf16.count
                let range = NSRange(location:offset,length:length)
                offset += length
                if let span = run[ChatMathSpan.self], let formula = formulas[span.number] {
                    replacements.append((range, formula))
                }
                // Only locally highlighted source gets token colors. Markdown
                // cannot select an arbitrary foreground for rich message text.
                if codeColors, let tokenColor = run.swiftUI.foregroundColor {
                    value.addAttribute(.foregroundColor,value:NSColor(tokenColor),range:range)
                }
                if let url = run.link, ["http","https","mailto"].contains(url.scheme?.lowercased() ?? "") {
                    value.addAttribute(.link,value:url,range:range)
                }
                guard let inline = run.inlinePresentationIntent else { continue }
                var face = font
                if inline.contains(.code) {
                    face = .monospacedSystemFont(ofSize:codeSize,weight:.regular)
                    value.addAttribute(.backgroundColor,value:NSColor(palette.shade.color),range:range)
                }
                if inline.contains(.stronglyEmphasized) { face = NSFontManager.shared.convert(face,toHaveTrait:.boldFontMask) }
                if inline.contains(.emphasized) { face = NSFontManager.shared.convert(face,toHaveTrait:.italicFontMask) }
                if inline.contains(.strikethrough) { value.addAttribute(.strikethroughStyle,value:1,range:range) }
                value.addAttribute(.font,value:face,range:range)
            }
        }
        if let needle = emphasis?.trimmed, !needle.isEmpty,
           let match = text.range(of:needle,options:[.caseInsensitive,.diacriticInsensitive]) {
            value.addAttributes([.backgroundColor:highlight,
                                 .font:NSFont.systemFont(ofSize:font.pointSize,weight:.semibold)],
                                range:NSRange(match,in:text))
        }
        for (range, formula) in replacements.reversed() {
            ChatMathSelection.install(formula.layout, at: range, in: value, color: color, alternative: formula.alternative)
        }
        view.hasMath = !replacements.isEmpty
        guard !view.attributedString().isEqual(to:value) else { return }
        let previous = view.string == value.string ? view.selectedRange() : NSRange(location:0,length:0)
        view.textStorage?.setAttributedString(value)
        view.setSelectedRange(previous)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SelectionTextView, context: Context) -> CGSize? {
        let limit = max(1, min(proposal.width ?? 1_000_000, 1_000_000))
        let size = view.attributedString().boundingRect(with:CGSize(width:limit,height:.greatestFiniteMagnitude),
            options:[.usesLineFragmentOrigin,.usesFontLeading]).size
        return CGSize(width:min(limit,ceil(size.width)),height:max(ceil(font.ascender - font.descender),ceil(size.height)))
    }
}
