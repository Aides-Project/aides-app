#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Native AppKit dispatch, isolated from the user's focus and event stream.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_PICKER_APPEARANCE"] == "1"))
@MainActor
struct PickerAppearanceInteractionTests {
    private final class Panel: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }

        var popup: DesktopPickerPanel? { childWindows?.compactMap { $0 as? DesktopPickerPanel }.first }

        func key(_ code: UInt16, _ text: String, flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeatKey, keyCode: code))
            NSApplication.shared.sendEvent(event)
        }

        func settle() async throws {
            contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        if let control = view as? T { return [control] }
        return view.subviews.flatMap { controls(type, in: $0) }
    }

    private func withPanel<Content: View>(language: AppLanguage = .english, ui: Int = 13,
        rtl: Bool = false, @ViewBuilder content: () throws -> Content,
        check: (Panel, [DesktopPickerTrigger]) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "picker-tests-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        localization.language = language
        try await DesktopLocalization.$shared.withValue(localization) {
            let dark = language == .simplifiedChinese
            let host = try NSHostingView(rootView: content()
                .fontWeight(.bold) // Deliberately hostile ancestor style.
                .padding(20).frame(width: rtl ? 340 : 550, height: 480, alignment: .top)
                .background(DesktopTheme.study.palette(dark: dark).surface.color)
                .environment(\.desktopAccent, DesktopAccent(theme: .study))
                .environment(\.desktopTypography, DesktopTypography(ui: ui))
                .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.locale, Locale(identifier: language.rawValue))
                .defaultAppStorage(prefs))
            let win = Panel(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            defer {
                win.makeFirstResponder(nil)
                win.close()
            }
            win.alphaValue = 0
            win.ignoresMouseEvents = true
            win.contentView = host
            win.center()
            win.orderBack(nil)
            try await win.settle()
            let triggers = controls(DesktopPickerTrigger.self, in: host)
                .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty }
                .sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
            try await check(win, triggers)
        }
    }

    private func mouse(_ view: NSView, _ kind: NSEvent.EventType) throws {
        let win = try #require(view.window)
        let frame = view.convert(view.bounds, to: nil)
        let location = NSPoint(x: frame.midX, y: frame.midY)
        let time = ProcessInfo.processInfo.systemUptime
        if kind == .mouseEntered || kind == .mouseExited {
            let event = try #require(NSEvent.enterExitEvent(with: kind, location: location, modifierFlags: [],
                timestamp: time, windowNumber: win.windowNumber, context: nil, eventNumber: 0,
                trackingNumber: 0, userData: nil))
            if kind == .mouseEntered { view.mouseEntered(with: event) } else { view.mouseExited(with: event) }
        } else {
            let event = try #require(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                timestamp: time, windowNumber: win.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1))
            NSApplication.shared.sendEvent(event)
        }
    }

    private func click(_ view: NSView) throws {
        try mouse(view, .leftMouseDown)
        try mouse(view, .leftMouseUp)
    }

    private func save(_ view: NSView, _ name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["AIDES_PICKER_EVIDENCE"] else { return }
        let pixels = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: pixels)
        let png = try #require(pixels.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    private func rows(in win: Panel, count: Int, evidence: String? = nil) throws -> [DesktopPickerButton] {
        let menu = try #require(win.popup?.contentView)
        #expect(menu.accessibilityRole() == .menu)
        let items = controls(DesktopPickerButton.self, in: menu)
        try #require(items.count == count)
        #expect(items.allSatisfy { $0.accessibilityRole() == .menuItem })
        if let evidence { try save(menu, evidence) }
        return items
    }

    @MainActor @Observable fileprivate final class Draft<Value> {
        var value: Value { didSet { writes += 1 } }
        var writes = 0
        init(_ value: Value) { self.value = value }
    }

    @Test(arguments: [AppLanguage.english, .simplifiedChinese])
    func localModelInStudy(_ language: AppLanguage) async throws {
        let model = ModelProfile(name: "Local Alpha", kind: .mlx, endpoint: "", model: "fixture", downloadAvailable: true)
        let draft = Draft<UUID?>(nil)
        let placeholder = language == .english ? "Choose a local model" : "选择本地模型"
        let ui = language == .english ? 13 : 20
        let tag = "study-" + language.rawValue
        try await withPanel(language: language, ui: ui) {
            DesktopPicker(L10n.text("Default local chat model"), selection: Bindable(draft).value,
                          options: LocalModelChoices.chat(defaultID: nil).options(for: nil, in: [model]),
                          placeholder: L10n.text("Choose a local model"))
        } check: { win, controls in
            try #require(controls.count == 1)
            let trigger = controls[0]
            #expect(trigger.accessibilityRole() == .popUpButton)
            #expect(trigger.accessibilityLabel() == L10n.text("Default local chat model"))
            #expect(trigger.accessibilityValue() as? String == placeholder)
            #expect(trigger.bounds.height == DesktopPickerStyle(palette: .init(theme: .study, dark: false),
                typography: .init(ui: ui), rtl: false).triggerHeight)
            let size = trigger.bounds.size
            try regular(trigger, text: placeholder, size: ui)
            try save(trigger, tag + "-placeholder")
            try mouse(trigger, .mouseEntered)
            #expect(trigger.hovered)
            try regular(trigger, text: placeholder, size: ui)
            try mouse(trigger, .leftMouseDown)
            #expect(trigger.pressed)
            try regular(trigger, text: placeholder, size: ui)
            try mouse(trigger, .leftMouseUp)
            try mouse(trigger, .mouseExited)
            try #require(trigger.isAccessibilityExpanded())
            #expect(trigger.bounds.size == size)
            try regular(trigger, text: placeholder, size: ui)
            let choices = try rows(in: win, count: 2)
            #expect(choices[0].isAccessibilitySelected() && !choices[1].isAccessibilitySelected())
            try regular(choices[0], text: placeholder, size: ui)
            try regular(choices[1], text: model.name, size: ui)
            try mouse(choices[1], .mouseEntered)
            #expect(choices[1].hovered && choices[0].isAccessibilitySelected())
            try regular(choices[1], text: model.name, size: ui)
            try save(try #require(win.popup?.contentView), tag + "-hover")
            try mouse(choices[1], .mouseExited)
            try win.key(53, "\u{1b}")
            #expect(win.popup == nil && win.firstResponder === trigger && draft.writes == 0)
            try win.key(49, " ")
            try win.key(125, "\u{f701}")
            let keyboard = try rows(in: win, count: 2, evidence: tag + "-keyboard")
            #expect(keyboard[1].isAccessibilityFocused() && keyboard[0].isAccessibilitySelected())
            try regular(keyboard[1], text: model.name, size: ui)
            try win.key(36, "\r")
            try win.key(36, "\r", repeatKey: true)
            try await win.settle()
            #expect(win.popup == nil && win.firstResponder === trigger)
            #expect(draft.writes == 1 && draft.value == model.id)
            #expect(trigger.accessibilityValue() as? String == model.name)
            try regular(trigger, text: model.name, size: ui)
            try save(trigger, tag + "-value")
            try win.key(126, "\u{f700}")
            let reopened = try rows(in: win, count: 2)
            #expect(reopened[1].isAccessibilitySelected())
            try regular(reopened[1], text: model.name, size: ui)
            try click(reopened[0])
            #expect(draft.writes == 2 && draft.value == nil && win.popup == nil)
        }
    }

    @Test func keyboardTraversalOutsideClickAndDisabledControls() async throws {
        let theme = Draft(DesktopTheme.study)
        let device = Draft("")
        let unavailable = SystemSelection(device: UUID(), grant: UUID(), cloud: false)
        let target = SystemSelection(device: UUID(), grant: UUID(), cloud: false)
        try await withPanel {
            VStack(spacing: 24) {
                DesktopPicker("Theme", selection: Bindable(theme).value, options: DesktopTheme.allCases.map {
                    DesktopOption($0, $0.title, swatch: $0.palette(dark: false).accent.color)
                })
                DesktopPicker("Device to monitor", selection: Bindable(device).value,
                    options: ComponentSystemPicker.options(choices: [target], target: unavailable,
                        label: { $0 == target.device ? "Test Mac" : "Offline" }))
                DesktopPicker("Disabled", selection: .constant(-1), options: [.init(1, "One")],
                              placeholder: "Missing value").disabled(true)
            }
        } check: { win, controls in
            try #require(controls.count == 3)
            let first = controls[0], second = controls[1], disabled = controls[2]
            #expect(!disabled.isAccessibilityEnabled() && !disabled.accessibilityPerformPress())
            try regular(disabled, text: "Missing value")
            try #require(first.accessibilityPerformShowMenu())
            let themes = try rows(in: win, count: 3, evidence: "theme")
            try regular(try #require(themes.first(where: { $0.isAccessibilitySelected() })), text: "Study")
            try win.key(126, "\u{f700}")
            try win.key(48, "\t")
            #expect(win.popup == nil && win.firstResponder === second && theme.writes == 0)
            try win.key(36, "\r")
            let devices = try rows(in: win, count: 3, evidence: "resource")
            #expect(!devices[1].isAccessibilityEnabled() && !devices[1].accessibilityPerformPress())
            try regular(devices[1], text: "Offline · Unavailable")
            try win.key(125, "\u{f701}")
            #expect(devices[2].isAccessibilityFocused())
            try win.key(48, "\t", flags: .shift)
            #expect(win.popup == nil && win.firstResponder === first && device.writes == 0)
            try win.key(36, "\r")
            let old = try #require(win.popup)
            try click(second)
            #expect(!old.isVisible && !first.isAccessibilityExpanded())
            #expect(second.isAccessibilityExpanded() && win.firstResponder === second)
            try win.key(125, "\u{f701}")
            try win.key(49, " ")
            #expect(device.value == target.selector && device.writes == 1 && theme.writes == 0)
        }
    }

    @Test func longListAndRightToLeft() async throws {
        let draft = Draft(73)
        let options = (0..<80).map { DesktopOption($0, "Resource \($0)", detail: "Details", disabled: $0 == 74) }
        try await withPanel(ui: 20, rtl: true) {
            DesktopPicker("Resource", selection: Bindable(draft).value, options: options)
        } check: { win, controls in
            let trigger = try #require(controls.first)
            try #require(trigger.accessibilityPerformShowMenu())
            let popup = try #require(win.popup)
            let items = try rows(in: win, count: 80, evidence: "rtl-large")
            let anchor = win.convertToScreen(trigger.convert(trigger.bounds, to: nil))
            #expect(abs(popup.frame.minX - anchor.minX) <= 1)
            #expect(abs(popup.frame.maxY - anchor.minY + 6) <= 1)
            #expect(items[73].isAccessibilitySelected() && !items[73].visibleRect.isEmpty)
            try regular(items[73], text: "Resource 73", size: 20, detail: "Details")
            try win.key(125, "\u{f701}")
            #expect(items[75].isAccessibilityFocused())
            try win.key(115, "\u{f729}")
            #expect(items[0].isAccessibilityFocused() && !items[0].visibleRect.isEmpty)
            try win.key(119, "\u{f72b}")
            #expect(items[79].isAccessibilityFocused() && !items[79].visibleRect.isEmpty)
            try win.key(53, "\u{1b}")
            #expect(win.popup == nil && draft.writes == 0 && win.firstResponder === trigger)
        }
    }

    @Test func componentHostUsesLocalizedLabelsAndWritesStableIDOnly() async throws {
        let node = ComponentJSON.object(["type": .string("picker"), "id": .string("filter"),
            "title": .string("@l10n:filter"), "options": .array([.string("all")]),
            "optionLabels": .array([.string("@l10n:all")])])
        let page = try ComponentPage(.object(["presentationVersion": .number(4), "title": .string("@l10n:filter"),
            "layout": .array([node])]), tables: [
                "en": .object(["filter": .string("Filter"), "all": .string("All")]),
                "zh-Hans": .object(["filter": .string("筛选"), "all": .string("全部")])
            ], preferences: ["zh-Hans"])
        let draft = Draft(ComponentJSON.object(["filter": .string(""), "draft": .string("保留")]))
        try await withPanel(language: .simplifiedChinese) {
            ComponentRenderer(page: page, data: [:], state: Bindable(draft).value,
                perform: { _, _ in Issue.record("Unexpected action") },
                navigate: { _ in Issue.record("Unexpected navigation") })
        } check: { win, controls in
            let trigger = try #require(controls.first)
            #expect(trigger.accessibilityLabel() == "筛选")
            #expect(trigger.accessibilityValue() as? String == "无")
            try #require(trigger.accessibilityPerformPress())
            let choices = try rows(in: win, count: 2, evidence: "host")
            #expect(choices[1].accessibilityLabel() == "全部")
            try regular(choices[1], text: "全部")
            try #require(choices[1].accessibilityPerformPress())
            #expect(draft.value == .object(["filter": .string("all"), "draft": .string("保留")]))
            #expect(draft.writes == 1 && win.popup == nil)
        }
    }
}

private extension PickerAppearanceInteractionTests {
    // Compare actual drawn font resources against independent AppKit draws on this Mac.
    // Full names distinguish variable-font weight axes. Only PDF subset tags are unstable.
    func drawnFonts(_ view: NSView) throws -> Set<String> {
        let provider = try #require(CGDataProvider(data: view.dataWithPDF(inside: view.bounds) as CFData))
        let document = try #require(CGPDFDocument(provider))
        let page = try #require(document.page(at: 1)?.dictionary)
        var resources: CGPDFDictionaryRef?
        var fonts: CGPDFDictionaryRef?
        try #require(CGPDFDictionaryGetDictionary(page, "Resources", &resources))
        let dictionary = try #require(resources)
        try #require(CGPDFDictionaryGetDictionary(dictionary, "Font", &fonts))
        var names: Set<String> = []
        CGPDFDictionaryApplyBlock(try #require(fonts), { _, object, _ in
            var reference: CGPDFDictionaryRef?
            var name: UnsafePointer<CChar>?
            if CGPDFObjectGetValue(object, .dictionary, &reference), let reference,
               CGPDFDictionaryGetName(reference, "BaseFont", &name), let name {
                let full = String(cString: name)
                names.insert(full.split(separator: "+", maxSplits: 1).last.map(String.init) ?? full)
            }
            return true
        }, nil)
        withExtendedLifetime(document) {}
        try #require(!names.isEmpty)
        return names
    }

    final class FontSample: NSView {
        var lines: [(String, CGFloat)] = []
        var weight: NSFont.Weight = .regular

        override func draw(_ dirtyRect: NSRect) {
            for (index, line) in lines.enumerated() {
                let font = NSFont.systemFont(ofSize: line.1, weight: weight)
                (line.0 as NSString).draw(at: CGPoint(x: 0, y: 40 * index), withAttributes: [.font: font])
            }
        }
    }

    func regular(_ view: NSView, text: String, size: Int = 13, detail: String? = nil,
                 sourceLocation: Testing.SourceLocation = #_sourceLocation) throws {
        let sample = FontSample(frame: CGRect(x: 0, y: 0, width: 600, height: 100))
        sample.lines = [(text, CGFloat(size))]
        if let detail { sample.lines.append((detail, DesktopTypography(ui: size).pointSize(for: .callout))) }
        let expected = try drawnFonts(sample)
        sample.weight = .medium
        #expect(try drawnFonts(sample) != expected, "Font probe must distinguish medium", sourceLocation: sourceLocation)
        let actual = try drawnFonts(view)
        #expect(actual == expected, "Expected Interface regular for \(text)", sourceLocation: sourceLocation)
    }
}
#endif
