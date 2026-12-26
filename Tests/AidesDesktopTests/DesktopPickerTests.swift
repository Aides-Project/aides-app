import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopPickerTests {
    @Test func allTextUsesRegularInterfaceMetrics() {
        let model = DesktopPickerItem(DesktopOption(1, "Choose a local model", systemImage: "desktopcomputer",
                                                    detail: "本地模型"))
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let palette = theme.palette(dark: dark, increased: true)
                var previousWidth: CGFloat = 0
                for size in [11, 13, 20] {
                    let type = DesktopTypography(ui: size, code: 26, content: 28)
                    let style = DesktopPickerStyle(palette: palette, typography: type, rtl: false)
                    #expect(style.font == NSFont.systemFont(ofSize: CGFloat(size), weight: .regular))
                    #expect(style.detailFont == NSFont.systemFont(ofSize: type.pointSize(for: .callout), weight: .regular))
                    #expect(style.rowHeight(model) > style.triggerHeight + style.detailFont.pointSize)
                    let width = style.idealWidth(model, trigger: true)
                    #expect(width > previousWidth)
                    previousWidth = width
                    if size == 13 { #expect(style.triggerHeight == 32) }
                }
            }
        }
    }

    @Test func optionalValuesAreSelectableAndTitlesAreNotIDs() {
        let none = DesktopPickerItem(DesktopOption<Int?>(nil, "System"))
        let sameTitle = DesktopPickerItem(DesktopOption<Int?>(2, "System"))
        let localized = DesktopPickerItem(DesktopOption<Int?>(nil, "跟随系统", disabled: true))
        #expect(none.id == AnyHashable(Optional<Int>.none))
        #expect(none.id != sameTitle.id)
        #expect(none.id == localized.id)
        #expect(none != localized)
    }

    @Test func panelFlipsClampsAndMirrorsTrailingAlignment() {
        let window = CGRect(x: -900, y: 80, width: 800, height: 560)
        let screen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        func panel(_ anchor: CGRect, rtl: Bool = false) -> CGRect {
            DesktopPickerStyle.panelFrame(anchor: anchor, window: window, screen: screen,
                                          desired: CGSize(width: 260, height: 288), rtl: rtl)
        }
        let upper = CGRect(x: -510, y: 510, width: 160, height: 32)
        #expect(panel(upper).maxY == upper.minY - 6)
        #expect(panel(upper).maxX == upper.maxX)
        #expect(panel(upper, rtl: true).minX == upper.minX)
        let lower = CGRect(x: -886, y: 90, width: 160, height: 32)
        #expect(panel(lower).minY == lower.maxY + 6)
        #expect(panel(lower).minX == window.minX + 8)
        let middle = CGRect(x: -312, y: 340, width: 160, height: 32)
        let constrained = panel(middle, rtl: true)
        #expect(constrained.maxX == window.maxX - 8)
        #expect(constrained.height < 288)
        #expect(window.contains(constrained))
        #expect(!constrained.intersects(middle))
    }

    @Test func tinySheetCanUseScreenSpace() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let sheet = CGRect(x: 20, y: 500, width: 140, height: 110)
        let anchor = CGRect(x: 25, y: 520, width: 120, height: 35)
        let panel = DesktopPickerStyle.panelFrame(anchor: anchor, window: sheet, screen: screen,
                                                  desired: CGSize(width: 230, height: 280), rtl: false)
        #expect(panel.width == 230)
        #expect(panel.maxY == anchor.minY - 6)
        #expect(screen.contains(panel))
        #expect(!sheet.contains(panel))
    }
}

#if DEBUG

extension DesktopPickerTests {
    private final class HiddenWindow: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }
    }

    @MainActor @Observable fileprivate final class Model {
        var selection = 1 { didSet { writes += 1 } }
        var writes = 0
        var options = [
            DesktopOption(1, "A"),
            DesktopOption(2, "Long title that moves this picker below its label"),
            DesktopOption(3, "C")
        ]
    }

    private struct Fixture: View {
        @Bindable var model: Model
        var body: some View {
            DesktopPicker("Resource", selection: $model.selection, options: model.options,
                          allowsReselection: true)
                .frame(width: 220, height: 120)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_APPEARANCE"] == "1"),
          arguments: [false, true])
    func pointerLeavingAnOptionCannotConfirmTheOldTarget(ontoDisabled: Bool) throws {
        _ = NSApplication.shared
        let window = HiddenWindow(contentRect: CGRect(x: 80, y: 100, width: 320, height: 400),
                                  styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        let button = DesktopPickerTrigger(frame: CGRect(x: 50, y: 300, width: 200, height: 32))
        window.contentView?.addSubview(button)
        let names = ["A", "B", "Offline", "D"] + (4..<40).map(String.init)
        let items = names.map {
            DesktopPickerItem(DesktopOption($0, $0, disabled: $0 == "Offline"))
        }
        var writes: [AnyHashable] = []
        button.configure(title: "Device", placeholder: "", items: items, selection: "A", enabled: true,
                         style: .init(palette: DesktopTheme.study.palette(dark: false),
                                      typography: DesktopTypography(), rtl: false)) { writes.append($0) }
        try #require(button.accessibilityPerformPress())
        let panel = try #require(window.childWindows?.first as? DesktopPickerPanel)
        let rows = try #require(panel.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        try #require(rows.count == items.count)

        @MainActor func pointer(_ index: Int, _ kind: NSEvent.EventType) throws {
            let row = rows[index]
            let rect = row.convert(row.bounds, to: nil)
            let event = try #require(NSEvent.enterExitEvent(with: kind, location: NSPoint(x: rect.midX, y: rect.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
            if kind == .mouseEntered { row.mouseEntered(with: event) } else { row.mouseExited(with: event) }
        }
        @MainActor func key(_ code: UInt16, _ text: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }
        try pointer(1, .mouseEntered)
        rows[39].scrollToVisible(rows[39].bounds)
        #expect(panel.confirmationID == nil)
        try key(49, " ")
        #expect(writes.isEmpty)
        rows[0].scrollToVisible(rows[0].bounds)
        try pointer(1, .mouseEntered)
        #expect(rows[1].hovered && panel.highlightedID == AnyHashable("B"))
        // Tracking events can arrive in either order at the boundary.
        if ontoDisabled { try pointer(2, .mouseEntered) }
        try pointer(1, .mouseExited)
        #expect(panel.highlightedID == nil)
        try key(36, "\r")
        #expect(writes.isEmpty)
        try #require(button.isAccessibilityExpanded())

        try pointer(1, .mouseEntered)
        try key(125, "\u{f701}")
        #expect(rows[3].isAccessibilityFocused() && !rows[1].hovered)
        try pointer(1, .mouseExited)
        #expect(panel.highlightedID == AnyHashable("D"))
        try pointer(0, .mouseEntered)
        #expect(!rows[3].isAccessibilityFocused() && rows[0].hovered)
        try pointer(1, .mouseEntered)
        try pointer(0, .mouseExited)
        try key(49, " ")
        #expect(writes == [AnyHashable("B")])
        #expect(!button.isAccessibilityExpanded())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_APPEARANCE"] == "1"))
    func wrappingAndRefreshingOptionsPreservesTheConfirmationTarget() async throws {
        _ = NSApplication.shared
        let model = Model()
        let host = NSHostingView(rootView: Fixture(model: model))
        let window = HiddenWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        defer { window.close() }

        @MainActor func trigger(in view: NSView) -> DesktopPickerTrigger? {
            if let button = view as? DesktopPickerTrigger { return button }
            return view.subviews.compactMap { trigger(in: $0) }.first
        }
        @MainActor func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        @MainActor func key(_ code: UInt16, _ text: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }

        try await settle()
        let button = try #require(trigger(in: host))
        let initialWidth = button.bounds.width
        try #require(button.accessibilityPerformShowMenu())
        try key(125, "\u{f701}")
        try key(36, "\r")
        try await settle()
        #expect(model.selection == 2 && model.writes == 1)
        #expect(button.bounds.width > initialWidth)
        #expect(window.firstResponder === button && trigger(in: host) === button)
        try #require(button.accessibilityPerformShowMenu())
        try key(125, "\u{f701}")
        model.options.removeLast()
        try await settle()
        #expect(!button.isAccessibilityExpanded())
        #expect(model.selection == 2 && model.writes == 1)
        try #require(button.accessibilityPerformShowMenu())
        model.options[1] = DesktopOption(2, "Offline", disabled: true)
        try await settle()
        #expect(!button.isAccessibilityExpanded() && button.isAccessibilityEnabled())
        #expect(model.selection == 2 && model.writes == 1)
        try #require(button.accessibilityPerformShowMenu())
        try key(36, "\r")
        #expect(model.selection == 1 && model.writes == 2)
        try await settle()
        try #require(button.accessibilityPerformShowMenu())
        try key(36, "\r")
        #expect(model.selection == 1 && model.writes == 3)
    }
}
#endif
