import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized)
struct ComponentSettingsPickerTests {
    @Test func onlySettingsWrapLongLabelsAndDetails() {
        let short = DesktopPickerItem(DesktopOption(0, "Store"))
        let long = DesktopPickerItem(DesktopOption(1, String(repeating: "a", count: 90) + " (B432)",
                                                   systemImage: "storefront", detail: "Read only"))
        #expect(!EnvironmentValues().componentSettingsPicker)
        for ui in [11, 13, 20] {
            let normal = DesktopPickerStyle(palette: DesktopTheme.study.palette(dark: false),
                                            typography: .init(ui: ui), rtl: false)
            var settings = normal
            settings.componentSettings = true
            #expect(settings.font == NSFont.systemFont(ofSize: CGFloat(ui), weight: .regular))
            #expect(settings.detailFont == NSFont.systemFont(ofSize: ui == 20 ? 18 : CGFloat(ui - 1), weight: .regular))
            if ui == 13 {
                #expect(settings.glyph == 16)
                #expect(settings.height(short, width: 200, trigger: true) == 32)
                #expect(settings.height(short, width: 200, trigger: false) == 35)
            }
            for trigger in [false, true] {
                let oneLine = trigger ? normal.triggerHeight : normal.rowHeight(long)
                #expect(normal.height(long, width: 200, trigger: trigger) == oneLine)
                let wrapped = settings.height(long, width: 200, trigger: trigger)
                #expect(wrapped > oneLine)
                #expect(wrapped > settings.height(long, width: 620, trigger: trigger))
            }
        }
    }

    @Test func componentOptionContrast() {
        var lowestTitle = Double.infinity
        var lowestDetail = Double.infinity
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                for active in [false, true] {
                    for increased in [false, true] {
                        let colors = DesktopPalette(theme: theme, dark: dark, active: active, increased: increased)
                        let selected = colors.selection.fill
                        for fill in [colors.surface, colors.hover.fill, selected, selected.mix(colors.surface, 0.22)] {
                            lowestTitle = min(lowestTitle, colors.text.contrast(with: fill))
                            lowestDetail = min(lowestDetail, colors.secondary.contrast(with: fill))
                        }
                    }
                }
            }
        }
        #expect(lowestTitle >= 4.5)
        #expect(lowestDetail >= 4.5)
        if ProcessInfo.processInfo.environment["AIDES_PICKER_EVIDENCE"] != nil {
            print("Component picker minimum label contrast \(lowestTitle), detail contrast \(lowestDetail)")
        }
    }

#if DEBUG
    private final class Panel: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }
    }

    @MainActor @Observable fileprivate final class Draft {
        var selection = 1 { didSet { edits += 1 } }
        var edits = 0
        var choices = [DesktopOption<Int>]()
    }

    private struct Fixture: View {
        @Bindable var draft: Draft
        let chinese: Bool

        var body: some View {
            DesktopPicker(chinese ? "店铺" : "Store", selection: $draft.selection, options: draft.choices)
                .accessibilityIdentifier("test-store")
                .environment(\.componentSettingsPicker, true)
                .environment(\.desktopTypography, DesktopTypography(ui: 20))
                .environment(\.desktopAccent, DesktopAccent(theme: .study))
                .environment(\.colorScheme, chinese ? .dark : .light)
                .fontWeight(.bold)
                .padding(24)
                .frame(width: 390, height: 580, alignment: .top)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_APPEARANCE"] == "1"),
          arguments: [false, true])
    func sameNameSelectionRefreshAndCancel(chinese: Bool) async throws {
        _ = NSApplication.shared
        let draft = Draft()
        let title = chinese ? "松林社区学校图书文具与美术材料供应商旗舰店" : "Pinewood Community School Books and Supplies"
        let first = DesktopOption(1, title + " (A341)", systemImage: "storefront")
        let expired = DesktopOption(2, chinese ? "已失效" : "Unavailable", disabled: true)
        let detail = chinese ? "仅查看库存" : "View stock only"
        let last = DesktopOption(3, title + " (B432)", systemImage: "storefront", detail: detail)
        draft.choices = [first, expired, last]
        let host = NSHostingView(rootView: Fixture(draft: draft, chinese: chinese))
        let window = Panel(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                           styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.makeFirstResponder(nil)
            window.close()
        }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.center()
        window.orderBack(nil)
        func picker(in view: NSView) -> DesktopPickerTrigger? {
            if let trigger = view as? DesktopPickerTrigger { return trigger }
            return view.subviews.compactMap { picker(in: $0) }.first
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        func key(_ code: UInt16, _ text: String) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }
        func click(_ view: NSView) throws {
            let surface = try #require(view.window)
            let bounds = view.convert(view.bounds, to: nil)
            let point = CGPoint(x: bounds.midX, y: bounds.midY)
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: surface.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApplication.shared.sendEvent(event)
            }
        }
        func save(_ view: NSView, _ suffix: String) throws {
            guard let directory = ProcessInfo.processInfo.environment["AIDES_PICKER_EVIDENCE"] else { return }
            let pixels = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: pixels)
            let png = try #require(pixels.representation(using: .png, properties: [:]))
            let name = "component-" + (chinese ? "zh-" : "en-") + suffix + ".png"
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
        }
        try await settle()
        let trigger = try #require(picker(in: host))
        #expect(trigger.accessibilityIdentifier() == "test-store")
        #expect(trigger.accessibilityValue() as? String == first.title)
        #expect(trigger.bounds.width <= 342 && trigger.bounds.height > 42)
        try save(trigger, "trigger")
        try #require(trigger.accessibilityPerformShowMenu())
        let popup = try #require(window.childWindows?.first as? DesktopPickerPanel)
        let surface = try #require(popup.contentView)
        let rows = try #require(surface.accessibilityChildren() as? [DesktopPickerButton])
        try #require(rows.count == 3)
        #expect(rows[0].isAccessibilitySelected() && rows[0].bounds.height > 42)
        #expect(!rows[1].accessibilityPerformPress())
        #expect(rows[2].accessibilityLabel() == last.title)
        #expect(rows[2].accessibilityHelp() == detail)
        try key(125, "\u{f701}")
        #expect(rows[2].isAccessibilityFocused() && rows[0].isAccessibilitySelected())
        try save(surface, "panel")
        try key(53, "\u{1b}")
        #expect(!trigger.isAccessibilityExpanded() && draft.edits == 0)
        #expect(window.firstResponder === trigger)

        try key(49, " ")
        try key(125, "\u{f701}")
        draft.choices.removeLast()
        try await settle()
        #expect(!trigger.isAccessibilityExpanded() && draft.edits == 0)
        draft.choices.append(last)
        try await settle()
        try key(49, " ")
        try key(125, "\u{f701}")
        try key(36, "\r")
        try await settle()
        #expect(draft.selection == 3 && draft.edits == 1)
        #expect(window.firstResponder === trigger && picker(in: host) === trigger)
        #expect(trigger.accessibilityValue() as? String == last.title)
        #expect(trigger.accessibilityHelp() == detail)
        try save(trigger, "selection")

        let calendar = chinese ? "运营日历" : "Events"
        let east = chinese ? "上海" : "Shanghai"
        let west = chinese ? "苏州" : "Suzhou"
        draft.choices = [.init(1, calendar, detail: east), .init(3, calendar, detail: west)]
        try await settle()
        #expect(trigger.accessibilityValue() as? String == calendar + " (" + west + ")")
        try click(trigger)
        let updated = try #require(window.childWindows?.first as? DesktopPickerPanel)
        let options = try #require(updated.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        try #require(options.count == 2)
        #expect(options[0].accessibilityLabel() == calendar && options[0].accessibilityHelp() == east)
        try click(options[0])
        try await settle()
        #expect(draft.selection == 1 && draft.edits == 2)
        #expect(trigger.accessibilityValue() as? String == calendar + " (" + east + ")")
        #expect(!trigger.isAccessibilityExpanded() && window.firstResponder === trigger)

        draft.choices[0] = DesktopOption(1, expired.title, disabled: true)
        try await settle()
        try #require(trigger.accessibilityPerformShowMenu())
        let stale = try #require(window.childWindows?.first as? DesktopPickerPanel)
        let current = try #require(stale.contentView?.accessibilityChildren() as? [DesktopPickerButton])
        try #require(current.count == 2)
        #expect(!current[0].isAccessibilityEnabled() && !current[0].isAccessibilitySelected())
        #expect(!current[0].isAccessibilityFocused() && !current[0].accessibilityPerformPress())
        #expect(current[1].isAccessibilityFocused() && !current[1].isAccessibilitySelected())
        try key(53, "\u{1b}")
        #expect(trigger.accessibilityValue() as? String == expired.title)
        #expect(draft.selection == 1 && draft.edits == 2)
    }
#endif
}
