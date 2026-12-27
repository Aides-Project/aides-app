import AppKit
import SwiftUI

@MainActor
@Observable
final class ChatComposerFocus {
    @ObservationIgnored weak var field: ComposerTextView?
    @ObservationIgnored private var range: NSRange?
    var isFocused = false

    func save() { range = field?.selectedRange() }

    func consume(_ mention: ComposerMention) {
        guard let field, field.isEditable, !field.hasMarkedText(), mention.isCurrent(in: field.string) else { return }
        field.insertText("", replacementRange: mention.range)
        range = field.selectedRange()
        restore()
    }

    func restore() {
        guard let field, field.isEditable, let window = field.window, !field.hasMarkedText(),
              window.makeFirstResponder(field) else { return }
        if let range, NSMaxRange(range) <= field.string.utf16.count { field.setSelectedRange(range) }
        range = nil
    }

    func resume() {
        if range != nil { restore() }
    }
}

struct ChatComposerInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    @Binding var text: String
    let placeholder: String
    let fontSize: CGFloat
    let send: () -> Void
    var sendAlternate: (() -> Void)? = nil
    var focus: ChatComposerFocus?
    var sources: ChatTurnSources?
    var presentSelection: ((SelectionRequest) -> Void)?
    @Environment(\.selectionContext) private var selectionContext

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let field = ComposerTextView(usingTextLayoutManager: false)
        focus?.field = field
        field.isRichText = false
        field.focusRingType = .none
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.allowsUndo = true
        field.drawsBackground = false
        field.isHorizontallyResizable = false
        field.isVerticallyResizable = true
        field.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.textContainer?.lineFragmentPadding = 0
        field.textContainerInset = .zero
        field.delegate = context.coordinator
        field.placeholder = placeholder
        field.setAccessibilityLabel(placeholder)
        field.setInputEnabled(enabled, focus: focus)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.focusRingType = .none
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = field
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.input = self
        guard let field = scroll.documentView as? ComposerTextView else { return }
        field.placeholder = placeholder
        field.setAccessibilityLabel(placeholder)
        field.actions = presentSelection.map { SelectionMenu(context:selectionContext,source:nil,present:$0) }
        if !field.hasMarkedText(), field.string != text {
            field.string = text
        }
        field.applyFontSize(fontSize)
        field.applyPalette(context.environment.desktopPalette)
        field.setInputEnabled(enabled, focus: focus)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let font = NSFont.systemFont(ofSize: fontSize)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let measured = (text + " ").boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        ).height
        return CGSize(width: width, height: min(7 * lineHeight, max(2 * lineHeight, ceil(measured))))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var input: ChatComposerInput

        init(_ input: ChatComposerInput) { self.input = input }

        func textDidChange(_ notification: Notification) {
            guard let field = notification.object as? ComposerTextView else { return }
            if input.text != field.string { input.text = field.string }
            guard let sources = input.sources else { return }
            guard !field.hasMarkedText(), !field.pasting else { sources.mention = nil; return }
            let typed = field.typedCharacter
            if sources.mention != nil || typed == "/" || typed == "@" {
                sources.mention = ComposerMention.parse(field.string, caret: field.selectedRange(),
                                                       typed: typed, prior: sources.mention)
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let field = notification.object as? ComposerTextView,
                  let mention = input.sources?.mention, !field.hasMarkedText(),
                  mention.isCurrent(in: field.string), field.selectedRange().location != NSMaxRange(mention.range)
            else { return }
            // NSTextView can change its selection before notifying the string edit.
            Task { @MainActor [weak self, weak field] in
                guard let self, let field, self.input.sources?.mention == mention,
                      field.selectedRange().location != NSMaxRange(mention.range) else { return }
                self.input.sources?.mention = nil
            }
        }

        func textView(_ field: NSTextView, doCommandBy command: Selector) -> Bool {
            guard field.isEditable else { return true }
            guard !field.hasMarkedText() else { return false }
            if let sources = input.sources, sources.mention != nil {
                switch command {
                case #selector(NSResponder.moveDown(_:)): return sources.move(1)
                case #selector(NSResponder.moveUp(_:)): return sources.move(-1)
                case #selector(NSResponder.cancelOperation(_:)): sources.mention = nil; return true
                default: break
                }
            }
            switch command {
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                let modifiers = (field as? ComposerTextView)?.editingModifiers ?? NSApp.currentEvent?.modifierFlags ?? []
                if modifiers.contains(.shift) || command == #selector(NSResponder.insertLineBreak(_:)) {
                    field.insertText("\n", replacementRange: field.selectedRange())
                    return true
                }
                guard command == #selector(NSResponder.insertNewline(_:)),
                      modifiers.intersection([.control, .option]).isEmpty else { return false }
                if input.sources?.chooseFocused() == true { return true }
                input.sources?.mention = nil
                if (field as? ComposerTextView)?.repeatingKey == true { return true }
                if modifiers.contains(.command), let alternate = input.sendAlternate { alternate() }
                else { input.send() }
                return true
            case #selector(NSResponder.insertTab(_:)):
                field.window?.selectNextKeyView(field)
                return true
            case #selector(NSResponder.insertBacktab(_:)):
                field.window?.selectPreviousKeyView(field)
                return true
            default:
                return false
            }
        }
    }
}

final class ComposerTextView: NSTextView {
    var actions: SelectionMenu?
    override func menu(for event: NSEvent) -> NSMenu? {
        let native = super.menu(for:event)
        return actions?.menu(native,in:self) ?? native
    }

    private var inputEnabled = true
    private weak var focus: ChatComposerFocus?

    // Focus changes also occur inside updateNSView when overlays open or
    // close. Read the settled responder on the next main actor turn.
    private func updateFocus() {
        Task { @MainActor [weak self] in
            guard let self, let focus, focus.field === self else { return }
            focus.isFocused = window?.firstResponder === self
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        updateFocus()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        updateFocus()
        return true
    }

    override var acceptsFirstResponder: Bool { inputEnabled && super.acceptsFirstResponder }
    override var canBecomeKeyView: Bool { inputEnabled && super.canBecomeKeyView }

    // SwiftUI overlays don't remove native text views from AppKit's Tab loop.
    // Release focus before disabling selection, then restore it only if this
    // editor had a saved selection when the overlay opened.
    func setInputEnabled(_ enabled: Bool, focus: ChatComposerFocus?) {
        self.focus = focus
        guard inputEnabled != enabled else { return }
        if !enabled, let window, window.firstResponder === self {
            focus?.save()
            window.makeFirstResponder(nil)
        }
        inputEnabled = enabled
        isEditable = enabled
        isSelectable = enabled
        if enabled { focus?.resume() }
    }

    // Attribute edits to the key delivered to this editor. The application's
    // current event may instead belong to another window or an input method.
    private(set) var typedCharacter: String?
    private(set) var editingModifiers: NSEvent.ModifierFlags?
    private(set) var repeatingKey = false

    // AppKit may consume Command-Return before NSTextView delegates receive
    // insertNewline. Handle exactly the focused composer's equivalent once.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard inputEnabled, window?.firstResponder === self, event.type == .keyDown,
              event.keyCode == 36 || event.keyCode == 76,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              let editor = delegate as? ChatComposerInput.Coordinator,
              let alternate = editor.input.sendAlternate else {
            return super.performKeyEquivalent(with: event)
        }
        guard !hasMarkedText() else { return false }
        if !event.isARepeat && editor.input.sources?.chooseFocused() != true { alternate() }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard inputEnabled else { return }
        editingModifiers = event.modifierFlags
        repeatingKey = event.isARepeat
        if !hasMarkedText(), !event.modifierFlags.contains(.command) { typedCharacter = event.characters }
        defer { typedCharacter = nil; editingModifiers = nil; repeatingKey = false }
        super.keyDown(with: event)
    }

    private(set) var pasting = false
    override func paste(_ sender: Any?) {
        pasting = true
        defer { pasting = false }
        super.paste(sender)
    }

    // AppKit owns the marked range during IME composition. Defer a size
    // change until it commits, then update both existing and future text.
    private var pendingFontSize: CGFloat?

    func applyFontSize(_ size: CGFloat) {
        if hasMarkedText() {
            pendingFontSize = size
            return
        }
        pendingFontSize = nil
        let requested = NSFont.systemFont(ofSize: size)
        guard font != requested || typingAttributes[.font] as? NSFont != requested else { return }
        font = requested
        typingAttributes[.font] = requested
        needsDisplay = true
    }

    // Changing attributes under a marked range can terminate composition.
    // Carry the newest appearance through the same deferral as type size.
    private var pendingPalette: DesktopPalette?
    private var placeholderColor = NSColor.placeholderTextColor

    func applyPalette(_ palette: DesktopPalette) {
        if hasMarkedText() {
            pendingPalette = palette
            return
        }
        pendingPalette = nil
        let ink = NSColor(palette.text.color)
        let placeholder = NSColor(palette.secondary.color)
        let caret = NSColor(palette.focus)
        guard textColor != ink || typingAttributes[.foregroundColor] as? NSColor != ink ||
            insertionPointColor != caret || placeholderColor != placeholder else { return }
        textColor = ink
        typingAttributes[.foregroundColor] = ink
        insertionPointColor = caret
        placeholderColor = placeholder
        needsDisplay = true
    }

    var placeholder = "" {
        didSet {
            if oldValue != placeholder { needsDisplay = true }
        }
    }

    var showsPlaceholder: Bool { string.isEmpty && !hasMarkedText() }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsPlaceholder, let font else { return }
        let origin = textContainerOrigin
        let lineHeight = ceil(layoutManager?.defaultLineHeight(for: font) ?? (font.ascender - font.descender + font.leading))
        let line = NSRect(
            x: origin.x, y: origin.y,
            width: max(0, bounds.maxX - origin.x), height: lineHeight
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        (placeholder as NSString).draw(
            with: line,
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: placeholderColor, .paragraphStyle: paragraph]
        )
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
    }

    override func unmarkText() {
        super.unmarkText()
        if let pendingFontSize { applyFontSize(pendingFontSize) }
        if let pendingPalette { applyPalette(pendingPalette) }
        needsDisplay = true
    }

    override func didChangeText() {
        super.didChangeText()
        if let pendingFontSize { applyFontSize(pendingFontSize) }
        if let pendingPalette { applyPalette(pendingPalette) }
        needsDisplay = true
    }
}
