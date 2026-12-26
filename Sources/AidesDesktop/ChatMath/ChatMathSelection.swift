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
}

struct ChatInlineFormula {
    let layout: ChatMathLayout
    let alternative: String
}
