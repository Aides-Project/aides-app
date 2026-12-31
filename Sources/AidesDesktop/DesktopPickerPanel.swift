import AppKit

private final class PickerDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class PickerRow: DesktopPickerButton {
    let item: DesktopPickerItem
    let style: DesktopPickerStyle
    let selected: Bool
    var keyboardFocus = false { didSet { needsDisplay = true } }
    var onHover: ((NSEvent) -> Void)?
    var onChoose: ((AnyHashable) -> Void)?

    init(frame: CGRect, item: DesktopPickerItem, style: DesktopPickerStyle, selected: Bool) {
        self.item = item
        self.style = style
        self.selected = selected
        super.init(frame: frame)
        toolTip = [item.title, item.detail].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(item.title)
        setAccessibilityHelp(item.detail)
        if let id = item.accessibilityIdentifier { setAccessibilityIdentifier(id) }
        setAccessibilityEnabled(!item.disabled)
        setAccessibilitySelected(selected)
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) {
        if !style.componentSettings || !item.disabled { super.mouseEntered(with: event) }
        onHover?(event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHover?(event)
    }

    override func isAccessibilityFocused() -> Bool {
        keyboardFocus || super.isAccessibilityFocused()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !item.disabled, let onChoose else { return false }
        onChoose(item.id)
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        style.draw(item, in: bounds, trigger: false, selected: selected,
                   enabled: !item.disabled, hovered: hovered, pressed: pressed, focused: keyboardFocus)
    }
}

final class DesktopPickerPanel: NSPanel {
    private var rows: [PickerRow] = []
    private var highlighted: PickerRow?
    private var pointerAtLastKey: CGPoint?
    private(set) var keyboard = false
    var highlightedID: AnyHashable? { highlighted?.item.id }
    var confirmationID: AnyHashable? {
        guard let row = highlighted, let scroll = row.enclosingScrollView,
              scroll.documentVisibleRect.intersects(row.frame),
              row.keyboardFocus || row.hovered || row.selected else { return nil }
        return row.item.id
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        hasShadow = true
        backgroundColor = .clear
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        worksWhenModal = true
        isExcludedFromWindowsMenu = true
    }

    func populate(items: [DesktopPickerItem], selection: AnyHashable?, leading: AnyHashable?, keyboard: Bool,
                  style: DesktopPickerStyle, title: String, anchor: CGRect, window: CGRect, screen: CGRect,
                  choose: @escaping (AnyHashable) -> Void) {
        let ideal = items.map { style.idealWidth($0, trigger: false) }.max() ?? 0
        let width = max(anchor.width, 184, min(ideal + 10, style.font.pointSize * 26))
        func placement(_ height: CGFloat) -> CGRect {
            DesktopPickerStyle.panelFrame(anchor: anchor, window: window, screen: screen,
                                          desired: CGSize(width: width, height: height), rtl: style.rtl)
        }
        let maximum = placement(style.triggerHeight * 9)
        // Allow for the panel inset and the screen/window limits before measuring
        // wrapped options. A legacy (non-overlay) scroller can narrow them further.
        let available = maximum.width - 10
        var heights = items.map { style.height($0, width: available, trigger: false) }
        let height = heights.reduce(0, +)
        setFrame(placement(min(height + 10, maximum.height)), display: false)
        let surface = NSView(frame: CGRect(origin: .zero, size: frame.size))
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor(style.palette.surface.color).cgColor
        surface.layer?.cornerRadius = 12
        surface.layer?.cornerCurve = .continuous
        surface.layer?.borderWidth = style.palette.increased ? 1 : 0.5
        surface.layer?.borderColor = NSColor(style.palette.edge.color).cgColor
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.menu)
        surface.setAccessibilityLabel(title)
        contentView = surface

        let scroll = NSScrollView(frame: surface.bounds.insetBy(dx: 5, dy: 5))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = height > scroll.frame.height
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        surface.addSubview(scroll)
        let rowWidth = scroll.contentSize.width
        if style.componentSettings && rowWidth != available {
            heights = items.map { style.height($0, width: rowWidth, trigger: false) }
        }
        let document = PickerDocument(frame: NSRect(x: 0, y: 0, width: rowWidth, height: heights.reduce(0, +)))
        scroll.documentView = document
        var y: CGFloat = 0
        rows.forEach {
            $0.onChoose = nil
            $0.onHover = nil
        }
        rows = zip(items, heights).map { item, rowHeight in
            let frame = CGRect(x: 0, y: y, width: document.frame.width, height: rowHeight)
            let selected = item.id == selection && !(style.componentSettings && item.disabled)
            let row = PickerRow(frame: frame, item: item, style: style, selected: selected)
            row.onChoose = choose
            row.onHover = { [weak self, weak row] event in
                if let row { self?.trackPointer(event, on: row) }
            }
            document.addSubview(row)
            y = frame.maxY
            return row
        }
        surface.setAccessibilityChildren(rows)
        surface.setAccessibilitySelectedChildren(rows.filter(\.selected))
        let target = rows.first { $0.item.id == leading && !$0.item.disabled }
            ?? rows.first { $0.selected && !$0.item.disabled }
            ?? rows.first { !$0.item.disabled }
        if let target {
            highlight(target, keyboard: keyboard)
            target.scrollToVisible(target.bounds)
        }
        invalidateShadow()
    }

    func move(forward: Bool, edge: Bool) {
        let candidates = rows.filter { !$0.item.disabled }
        guard let first = candidates.first, let last = candidates.last else { return }
        if !edge, let index = candidates.firstIndex(where: { $0 === highlighted }) {
            highlight(candidates[min(candidates.count - 1, max(0, index + (forward ? 1 : -1)))], keyboard: true)
        } else {
            highlight(forward ? first : last, keyboard: true)
        }
    }

    func find(prefix: String) {
        if let row = rows.first(where: { !$0.item.disabled &&
            $0.item.title.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
        }) {
            highlight(row, keyboard: true)
        }
    }

    private func trackPointer(_ event: NSEvent, on row: PickerRow) {
        if event.type == .mouseExited {
            // AppKit may deliver an exit after another row has gained focus.
            guard !keyboard, highlighted === row else { return }
        } else {
            // Scrolling to the keyboard target can synthesize an enter
            // under a stationary pointer. It must not redirect Return.
            if let position = pointerAtLastKey,
               convertPoint(toScreen: event.locationInWindow) == position {
                row.hovered = false
                return
            }
            if !row.item.disabled {
                highlight(row, keyboard: false)
                return
            }
        }
        highlighted?.keyboardFocus = false
        highlighted?.hovered = false
        highlighted = nil
        pointerAtLastKey = nil
        keyboard = false
    }

    private func highlight(_ row: PickerRow, keyboard: Bool) {
        self.keyboard = keyboard
        pointerAtLastKey = keyboard ? NSEvent.mouseLocation : nil
        highlighted?.keyboardFocus = false
        if keyboard || highlighted !== row { highlighted?.hovered = false }
        highlighted = row
        row.keyboardFocus = keyboard
        if keyboard {
            row.scrollToVisible(row.bounds)
            NSAccessibility.post(element: row, notification: .focusedUIElementChanged)
        }
    }
}
