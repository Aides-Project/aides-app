import AppKit

/// An attachment occupies exactly one UTF-16 unit. Reconstruct selected source
/// only for actual host-created attachments. Never expand a literal U+FFFC.
enum ChatMathSelection {
    private static let latex = NSAttributedString.Key("aides.chat.latex")

    static func install(_ layout: ChatMathLayout, at range: NSRange, in text: NSMutableAttributedString,
                        color: NSColor, alternative: String) {
        let raw = (text.string as NSString).substring(with: range)
        let image = layout.image(color: color)
        image.accessibilityDescription = alternative
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: -layout.descent, width: layout.width, height: layout.height)
        let placed = NSMutableAttributedString(attachment: attachment)
        let character = NSRange(location: 0, length: 1)
        placed.addAttribute(latex, value: raw, range: character)
        if let paragraph = text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) {
            placed.addAttribute(.paragraphStyle, value: paragraph, range: character)
        }
        text.replaceCharacters(in: range, with: placed)
    }

    static func expanded(_ text: NSAttributedString, _ range: NSRange) -> String? {
        guard range.length > 0, range.location >= 0, range.location != NSNotFound,
              range.length <= text.length - range.location,
              (text.string as NSString).rangeOfComposedCharacterSequences(for: range) == range else { return nil }
        var result = ""
        var hasMath = false
        text.enumerateAttribute(latex, in: range) { raw, part, _ in
            if let raw = raw as? String {
                // Adjacent identical formulae may share one attributed range.
                result += String(repeating: raw, count: part.length)
                hasMath = true
            } else {
                result += (text.string as NSString).substring(with: part)
            }
        }
        return hasMath ? result : nil
    }

    /// Preserve a mixed selection and its ordinary Copy command. Without a
    /// selection, identify the actual attachment under the pointer, including
    /// repeated copies of the same TeX. Ignore the nearest glyph in a margin.
    @MainActor
    static func menu(for event: NSEvent, in view: SelectionTextView, base: NSMenu?) -> NSMenu? {
        guard view.isSelectable, let storage = view.textStorage, view.selectedRanges.count == 1 else { return base }
        let selection = view.selectedRange()
        let range: NSRange
        if selection.length > 0 {
            guard selection.length == 1 else { return base }
            range = selection
        } else {
            guard let manager = view.layoutManager, let container = view.textContainer else { return base }
            let location = view.convert(event.locationInWindow, from: nil)
            let point = CGPoint(x: location.x - view.textContainerOrigin.x, y: location.y - view.textContainerOrigin.y)
            let glyph = manager.glyphIndex(for: point, in: container)
            guard glyph < manager.numberOfGlyphs,
                  manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point)
            else { return base }
            range = NSRange(location: manager.characterIndexForGlyph(at: glyph), length: 1)
        }
        guard let raw = expanded(storage, range) else { return base }
        let menu = base ?? NSMenu()
        for item in menu.items where item.identifier?.rawValue == "aides.selection.latex" {
            (item as? SelectionMenuItem)?.discard()
            menu.removeItem(item)
        }
        if selection.length > 0, let copy = menu.items.first(where: { $0.action == #selector(NSText.copy(_:)) }) {
            menu.removeItem(copy)
        }
        let item = SelectionMenuItem(L10n.text("Copy LaTeX"), id: "latex") { [weak view, weak window = view.window] in
            guard let view, let window, view.window === window, view.canCopy(), view.actions?.context?.active() != false,
                  view.selectedRange() == selection, let current = view.textStorage,
                  expanded(current, range) == raw else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(raw, forType: .string)
        }
        menu.insertItem(item, at: 0)
        return menu
    }
}

struct ChatInlineFormula {
    let layout: ChatMathLayout
    let alternative: String
}
