import AppKit

struct ChatCitationMarker {
    let number: Int
    let title: String
    let open: @MainActor () -> Void
}

/// A real button at the end of the final TextKit line. Never put an internal
/// URL, a synthetic character or a button title in the selectable text.
@MainActor
final class ChatCitationBadge: NSButton {
    private var open: (@MainActor () -> Void)?

    func configure(_ marker: ChatCitationMarker, size: CGFloat, ink: NSColor, tint: NSColor) {
        self.open = marker.open
        target = self
        action = #selector(showSource)
        isBordered = false
        isEnabled = true
        setButtonType(.momentaryChange)
        wantsLayer = true
        let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, size * 0.74), weight: .medium)
        attributedTitle = NSAttributedString(string: ChatCitation.displayNumber(marker.number), attributes: [
            .font: font, .foregroundColor: ink
        ])
        let height = ceil(size * 1.28)
        setFrameSize(NSSize(width: max(height, ceil(attributedTitle.size().width + size * 0.7)), height: height))
        layer?.backgroundColor = tint.cgColor
        layer?.cornerRadius = height / 2
        toolTip = marker.title
        setAccessibilityLabel(marker.title)
        setAccessibilityIdentifier("chat-source-marker")
    }

    @objc private func showSource() { open?() }

    func position(in view: NSTextView) {
        guard let manager = view.layoutManager, let container = view.textContainer,
              view.bounds.width >= bounds.width else { isHidden = true; return }
        manager.ensureLayout(for: container)
        let last = manager.numberOfGlyphs - 1
        guard last >= 0 else { isHidden = true; return }
        let line = manager.lineFragmentUsedRect(forGlyphAt: last, effectiveRange: nil)
        let x = ceil(view.textContainerOrigin.x + line.maxX) + 3
        isHidden = x + bounds.width > ceil(view.bounds.width)
        if !isHidden { setFrameOrigin(.init(x: x, y: floor(view.textContainerOrigin.y + line.minY))) }
    }
}
