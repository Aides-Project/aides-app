import AidesCore
import AppKit
import SwiftUI

/// An isolated, read-only AppKit text view gives the native contextual menu
/// the exact UTF-16 selection. No global event monitor or clipboard polling.
struct SelectionText: View {
    enum Style { case body, content, message, code, bubble }
    let text: String
    let rich: AttributedString?
    let headingSize: CGFloat?
    let bold: Bool
    var style: Style
    let foreground: Color?
    let emphasis: String?
    var weight: NSFont.Weight?
    var lineHeight: CGFloat?
    var numeric = false
    var alignment: NSTextAlignment = .left
    var canCopy: @MainActor () -> Bool = { true }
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
         formulas: [Int: ChatInlineFormula] = [:], weight: NSFont.Weight? = nil,
         lineHeight: CGFloat? = nil, foreground: Color? = nil, numeric: Bool = false,
         alignment: NSTextAlignment = .left, canCopy: @escaping @MainActor () -> Bool = { true }) {
        self.weight = weight
        self.lineHeight = lineHeight
        self.numeric = numeric
        self.alignment = alignment
        self.canCopy = canCopy
        self.formulas = formulas
        self.rich = rich
        self.text = String(rich.characters)
        self.headingSize = headingSize
        self.bold = bold || headingSize != nil
        self.style = style
        self.foreground = foreground
        self.emphasis = nil
    }

    var body: some View {
        let size = switch style {
        case .body: typography.uiSize
        case .content, .message, .bubble: typography.contentSize
        case .code: typography.codeSize
        }
        let metrics = ChatReadingMetrics(typography)
        let target: CGFloat = switch style {
        case .body, .content: 0
        case .bubble: metrics.bubbleLineHeight
        case .message: headingSize.map { $0 * 1.42 } ?? metrics.bodyLineHeight
        case .code: metrics.codeLineHeight
        }
        let face = weight ?? (bold ? .semibold : .regular)
        let font: NSFont = switch style {
        case .code: .monospacedSystemFont(ofSize: size, weight: .regular)
        default: numeric ? .monospacedDigitSystemFont(ofSize: headingSize ?? size, weight: face)
                         : .systemFont(ofSize: headingSize ?? size, weight: face)
        }
        let height = lineHeight ?? target
        let baseline = ceil(font.ascender + ChatReadingMetrics.extraLineSpacing(font: font, target: height) / 2)
        SelectionTextField(text: text, rich: rich, codeSize: style == .message ? metrics.inlineCodeSize : typography.codeSize,
            font: font, lineHeight: height, alignment: alignment, canCopy: canCopy,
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
    var pauseFollowing: (@MainActor () -> Void)?
    var canCopy: @MainActor () -> Bool = { true }
    weak var paragraphs: ChatParagraphSelection?
    var footnote: ((URL) -> Void)?
    var inlineBackground: NSColor?
    var citationBadge: ChatCitationBadge?

    override func layout() {
        super.layout()
        citationBadge?.position(in: self)
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        pauseFollowing?()
        if let url = link as? URL, url.scheme == "aides-footnote" {
            footnote?(url)
            return
        }
        super.clicked(onLink: link, at: charIndex)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let inlineBackground, let storage = textStorage, let manager = layoutManager, let container = textContainer {
            let visible = manager.glyphRange(forBoundingRect: dirtyRect, in: container)
            let range = manager.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
            storage.enumerateAttribute(.readingCode, in: range) { value, part, _ in
                guard let padding = value as? CGFloat else { return }
                let glyphs = manager.glyphRange(forCharacterRange: part, actualCharacterRange: nil)
                manager.enumerateEnclosingRects(forGlyphRange: glyphs,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                    let pill = rect.insetBy(dx: -padding / 2, dy: min(rect.height * 0.08, 3))
                    inlineBackground.setFill()
                    NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
                }
            }
        }
        super.draw(dirtyRect)
    }

    var hasMath = false
    var selectedMathSource: String? {
        guard hasMath, selectedRanges.count == 1, let textStorage else { return nil }
        return ChatMathSelection.expanded(textStorage, selectedRange())
    }

    override func mouseDown(with event: NSEvent) {
        if paragraphs?.track(event, in: self) != true { super.mouseDown(with: event) }
        if selectedRange().length > 0 || paragraphs?.spansFields == true { pauseFollowing?() }
    }

    override func keyDown(with event: NSEvent) {
        if paragraphs?.spansFields == true { paragraphs?.clear() }
        super.keyDown(with: event)
        if selectedRange().length > 0 { pauseFollowing?() }
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, paragraphs?.spansFields == true { paragraphs?.clear() }
        return resigned
    }

    override func copy(_ sender: Any?) {
        guard canCopy(), actions?.context?.active() != false else { return }
        if selectedRange().length > 0 || paragraphs?.spansFields == true { pauseFollowing?() }
        if let paragraphs, paragraphs.spansFields {
            guard let window, let text = paragraphs.text(in: window) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            return
        }
        guard let source = selectedMathSource else { super.copy(sender); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard canCopy() else { return nil }
        if paragraphs?.spansFields == true {
            let menu = NSMenu()
            let copy = menu.addItem(withTitle: L10n.text("Copy"), action: #selector(copy(_:)), keyEquivalent: "")
            copy.target = self
            return menu
        }
        let base: NSMenu?
        if let actions, SelectionMenu.excerpt(self) != nil { base = actions.menu(nil, in: self) }
        else { base = super.menu(for: event) }
        return hasMath ? ChatMathSelection.menu(for: event, in: self, base: base) : base
    }
}

private extension NSAttributedString.Key {
    static let readingCode = Self("aides.chat.inline-code")
}

private struct SelectionTextField: NSViewRepresentable {
    let text: String
    let rich: AttributedString?
    let codeSize: CGFloat
    let font: NSFont
    let lineHeight: CGFloat
    let alignment: NSTextAlignment
    let canCopy: @MainActor () -> Bool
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
        let group = !codeColors && rich != nil && actions.source == nil && context.environment.chatParagraphIndex != nil
            ? context.environment.chatParagraphGroup : nil
        if group !== view.paragraphs {
            view.paragraphs?.remove(view)
            view.paragraphs = group
            group?.register(view)
        }
        view.actions = actions
        view.pauseFollowing = context.environment.pauseChatFollowing
        view.canCopy = canCopy
        let openURL = context.environment.openURL
        view.footnote = { url in openURL(url) }
        let palette = context.environment.desktopPalette
        view.linkTextAttributes = [.foregroundColor: NSColor(palette.link),
                                   .underlineStyle: NSUnderlineStyle.single.rawValue]
        let paragraph = NSMutableParagraphStyle()
        if let marker = context.environment.chatCitationMarker, !codeColors, !text.isEmpty {
            let badge = view.citationBadge ?? ChatCitationBadge(frame: .zero)
            badge.configure(marker, size: font.pointSize, ink: NSColor(palette.selection.foreground),
                            tint: NSColor(palette.selection.background))
            if badge.superview !== view { view.addSubview(badge) }
            view.citationBadge = badge
            paragraph.tailIndent = -(badge.bounds.width + 5)
            view.needsLayout = true
        } else if let badge = view.citationBadge {
            badge.removeFromSuperview()
            view.citationBadge = nil
        }
        paragraph.minimumLineHeight = lineHeight
        paragraph.alignment = alignment
        if codeColors {
            paragraph.lineBreakMode = .byCharWrapping
            paragraph.tabStops = []
            paragraph.defaultTabInterval = ("    " as NSString).size(withAttributes: [.font: font]).width
        }
        view.inlineBackground = nil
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
                if !codeColors, let url = run.link, ["http","https","mailto","aides-footnote"].contains(url.scheme?.lowercased() ?? "") {
                    value.addAttribute(.link,value:url,range:range)
                }
                guard let inline = run.inlinePresentationIntent else { continue }
                var face = font
                if inline.contains(.code) {
                    face = .monospacedSystemFont(ofSize:codeSize,weight:.regular)
                    let padding = codeSize * 0.31
                    view.inlineBackground = NSColor(palette.shade.color)
                    value.addAttribute(.readingCode, value: padding, range: range)
                    // Advance adjacent glyphs without inserting any characters.
                    if range.location > 0 {
                        let before = (text as NSString).rangeOfComposedCharacterSequence(at: range.location - 1)
                        value.addAttribute(.kern, value: padding, range: before)
                    }
                    if NSMaxRange(range) < value.length, range.length > 0 {
                        let end = (text as NSString).rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1)
                        value.addAttribute(.kern, value: padding, range: end)
                    }
                }
                if inline.contains(.stronglyEmphasized), !inline.contains(.code) {
                    face = .systemFont(ofSize: face.pointSize, weight: .semibold)
                }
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
        let sameText = view.string.utf8.elementsEqual(value.string.utf8)
        if !sameText { view.paragraphs?.clear() }
        let previous = sameText ? view.selectedRange() : NSRange(location:0,length:0)
        view.textStorage?.setAttributedString(value)
        context.coordinator.set(value, omitInsertionLine: codeColors)
        view.setSelectedRange(previous)
    }

    static func dismantleNSView(_ view: SelectionTextView, coordinator: ChatTextMeasurement) {
        view.paragraphs?.remove(view)
        view.actions?.memory?.fields.remove(view)
        view.actions = nil
        view.pauseFollowing = nil
        view.footnote = nil
        view.citationBadge?.removeFromSuperview()
        view.citationBadge = nil
        view.canCopy = { false }
    }

    func makeCoordinator() -> ChatTextMeasurement { ChatTextMeasurement() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SelectionTextView, context: Context) -> CGSize? {
        let limit = max(1, min(proposal.width ?? 1_000_000, 1_000_000))
        let size = context.coordinator.measure(width: limit)
        let width = codeColors || alignment != .left || view.citationBadge != nil ? limit : min(limit, ceil(size.width))
        return CGSize(width: width, height: max(lineHeight, ceil(font.ascender - font.descender), ceil(size.height)))
    }
}

/// A private TextKit stack measures the same runs, attachment bounds and
/// fallback fonts without disturbing the live text container or its selection.
@MainActor
final class ChatTextMeasurement {
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container = NSTextContainer()
    private var sizes: [CGFloat: CGSize] = [:]
    private var omitInsertionLine = false

    init() {
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
    }

    func set(_ text: NSAttributedString, omitInsertionLine: Bool = false) {
        self.omitInsertionLine = omitInsertionLine
        sizes.removeAll(keepingCapacity: true)
        storage.setAttributedString(text)
    }

    func measure(width: CGFloat) -> CGSize {
        if let cached = sizes[width] { return cached }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        let bounds = manager.usedRect(for: container)
        // TextKit reserves a spare insertion line after a final terminator.
        // In a passive code block measure through the last *actual* glyph,
        // preserving every blank line and the terminator in selectable storage.
        let last = manager.numberOfGlyphs - 1
        let height = omitInsertionLine && last >= 0 && !manager.extraLineFragmentRect.isEmpty
            ? manager.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).maxY : bounds.maxY
        let size = CGSize(width: bounds.maxX, height: height)
        if sizes.count >= 4 { sizes.removeAll(keepingCapacity: true) }
        sizes[width] = size
        return size
    }
}
