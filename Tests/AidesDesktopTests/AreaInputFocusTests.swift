#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized)
@MainActor
struct AreaInputFocusTests {
    @MainActor @Observable fileprivate final class Draft {
        var name = ""
        var code = ""
        var details = ""
        var iconWrites = 0
        var tintWrites = 0
        var icon: AreaIcon = .folder { didSet { iconWrites += 1 } }
        var tint: AreaTint = .monochrome { didSet { tintWrites += 1 } }
        var submitting = false
        var submissions = 0
        var canceled = 0
        var enabled = false
    }

    private struct Fixture: View {
        @Bindable var draft: Draft

        var body: some View {
            Form {
                AreaDetailsFields(name: $draft.name, icon: $draft.icon, tint: $draft.tint,
                                  submitting: draft.submitting, submitName: { draft.submissions += 1 })
            }
            .formStyle(.desktopSettings)
            .frame(width: 520, height: 480)
        }
    }

    private func inputs(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField, field.isEditable { return [field] }
        return view.subviews.flatMap { inputs(in: $0) }
    }

    // The first setting is the name. Its trailing 28pt button unlocks
    // the editor. Never use a retained, detached editor after a blur.
    private func pencil(_ host: NSView, inset: CGFloat = DesktopSurface.pageInset) -> NSPoint {
        let frame = host.convert(host.bounds, to: nil)
        return NSPoint(x: frame.maxX - inset - 14, y: frame.maxY - inset - 14)
    }

    private func activeName(_ host: NSView, search: NSTextField) throws -> NSTextField {
        let field = try #require(inputs(in: host).first { $0 !== search })
        try #require(field.currentEditor() != nil)
        return field
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func outsideClicksEndEditingWithoutSavingOrDiscardingDrafts() async throws {
        _ = NSApplication.shared
        let suite = "aides.tests.area-focus." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        try await DesktopLocalization.$shared.withValue(DesktopLocalization(preferences: preferences)) {
            let draft = Draft()
            let host = NSHostingView(rootView: Fixture(draft: draft).defaultAppStorage(preferences))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                  styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = host
            window.orderBack(nil)

            @MainActor func settle() async throws {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded()
            }
            @MainActor func click(_ point: NSPoint) async throws {
                for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    // Local event monitors run before dispatch to this test's hidden window.
                    NSApplication.shared.sendEvent(event)
                }
                try await settle()
            }

            try await settle()
            let search = try #require(inputs(in: host).first)
            #expect(inputs(in: host).count == 1)
            try await click(pencil(host))
            let name = try activeName(host, search: search)
            let editor = try #require(name.currentEditor() as? NSTextView)
            editor.insertText("Draft", replacementRange: NSRange(location: 0, length: 0))
            try await settle()

            // Click the name input's inner padding, outside the native field editor.
            let frame = name.convert(name.bounds, to: nil)
            try await click(NSPoint(x: frame.minX - 5, y: frame.midY))
            #expect(name.currentEditor() === editor)
            let blank = NSPoint(x: 8, y: 8)
            try await click(blank)
            #expect(name.currentEditor() == nil)
            #expect(draft.name == "Draft")

            #expect(inputs(in: host).count == 1)
            try await click(NSPoint(x: frame.minX, y: pencil(host).y))
            #expect(inputs(in: host).count == 1 && draft.name == "Draft")
            try await click(pencil(host))
            let reopened = try activeName(host, search: search)
            #expect(reopened.stringValue == "Draft")
            try #require(window.makeFirstResponder(search))
            let filter = try #require(search.currentEditor() as? NSTextView)
            filter.insertText("book", replacementRange: NSRange(location: 0, length: 0))
            try await settle()
            #expect(search.currentEditor() === filter)
            try await click(blank)
            #expect(search.currentEditor() == nil)
            #expect(search.stringValue == "book")
            #expect(draft.name == "Draft" && draft.submissions == 0)

            draft.submitting = true
            try await settle()
            try await click(pencil(host))
            #expect(!search.isEnabled && inputs(in: host).count == 1)
            draft.submitting = false
            try await settle()
            #expect(search.isEnabled && search.currentEditor() == nil && inputs(in: host).count == 1)
            try await click(pencil(host))
            let retry = try activeName(host, search: search)
            #expect(retry.stringValue == "Draft" && draft.submissions == 0)
            try await click(blank)
            window.orderOut(nil)
            #expect(!window.isVisible)
        }
    }

    // A nonactivating panel ordered behind other windows gets native hit testing.
    // Ignore physical events and send synthetic events only through this test app.
    private final class Panel: NSPanel {
        var menuPresses = 0

        override func sendEvent(_ event: NSEvent) {
            // Count the first click delivered to the trigger after the blur
            // monitor. Do not open a child window over the user's desktop.
            if event.type == .leftMouseDown || event.type == .leftMouseUp,
               contentView?.hitTest(event.locationInWindow) is DesktopPickerTrigger {
                if event.type == .leftMouseDown { menuPresses += 1 }
                return
            }
            super.sendEvent(event)
        }

        func settle() async throws {
            contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            contentView?.layoutSubtreeIfNeeded()
        }

        func click(_ point: NSPoint) async throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApplication.shared.sendEvent(event)
            }
            try await settle()
        }

        func click(_ target: NSView) async throws {
            let rect = target.convert(target.bounds, to: nil)
            try await click(NSPoint(x: rect.midX, y: rect.midY))
        }
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        let matches = (view as? T).map { [$0] } ?? []
        return matches + view.subviews.flatMap { views(type, in: $0) }
    }

    private func withPanel<Content: View>(_ content: Content, language: AppLanguage = .simplifiedChinese,
                                          test: (Panel, NSView) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "aides.tests.focus-panel." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        localization.language = language
        try await DesktopLocalization.$shared.withValue(localization) {
            let host = NSHostingView(rootView: content.defaultAppStorage(preferences))
            let panel = Panel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.contentView = host
            panel.orderBack(nil)
            try await panel.settle()
            try await test(panel, host)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_AREA_APPEARANCE"] != nil))
    func themedAreaNameAndIconControls() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["AIDES_AREA_APPEARANCE"])
        let destination = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for theme in DesktopTheme.allCases {
            for dark in [false, true] {
                let typography = DesktopTypography(ui: dark ? 20 : 13)
                // Run once per process language. AppKit can schedule redraws
                // outside a test task's localization override.
                let language = DesktopLocalization.shared.language.resolved
                let draft = Draft()
                draft.name = language == .simplifiedChinese ? "产品规划与季度目标" : "Design"
                draft.icon = .briefcase
                draft.tint = .indigo
                let content = AreaDetailsFields(name: Bindable(draft).name, icon: Bindable(draft).icon,
                    tint: Bindable(draft).tint, submitting: false, submitName: { draft.submissions += 1 }, showNameHint: true)
                    .padding(22)
                    .frame(width: dark ? 340 : 520, height: dark ? 600 : 440, alignment: .topLeading)
                    .background(theme.palette(dark: dark).surface.color)
                    .environment(\.desktopTypography, typography)
                    .environment(\.desktopAccent, DesktopAccent(theme: theme))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.locale, Locale(identifier: language.rawValue))
                try await withPanel(content, language: language) { panel, host in
                    panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    try await panel.settle()
                    @MainActor func snapshot(_ state: String) throws {
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        let png = try #require(bitmap.representation(using: .png, properties: [:]))
                        let mode = dark ? "dark" : "light"
                        let name = "\(theme.rawValue)-\(language.rawValue)-\(mode)-\(state).png"
                        try png.write(to: destination.appendingPathComponent(name))
                    }
                    let category = try #require(views(DesktopPickerTrigger.self, in: host).first)
                    let search = try #require(inputs(in: host).first)
                    #expect(inputs(in: host).count == 1)
                    #expect(category.accessibilityValue() as? String == L10n.lookup("All", language: language))
                    try snapshot("locked")
                    try await panel.click(pencil(host, inset: 22))
                    let field = try activeName(host, search: search)
                    #expect(field.stringValue == draft.name)
                    for view in [category as NSView, search, field] {
                        let rect = view.convert(view.bounds, to: host)
                        #expect(!rect.isEmpty && host.bounds.contains(rect))
                    }
                    #expect(category.accessibilityValue() as? String == L10n.lookup("All", language: language))
                    try snapshot("editing")
                    try await panel.click(NSPoint(x: 8, y: 8))
                    #expect(inputs(in: host).count == 1 && draft.submissions == 0)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func singleClicksTransferCompositionAndReachControls() async throws {
        let draft = Draft()
        try await withPanel(Fixture(draft: draft)) { panel, host in
            let search = try #require(inputs(in: host).first)
            try await panel.click(pencil(host))
            let name = try activeName(host, search: search)
            let editor = try #require(name.currentEditor() as? NSTextView)
            editor.setMarkedText("gongzuo", selectedRange: NSRange(location: 7, length: 0),
                                 replacementRange: editor.selectedRange())
            try await panel.settle()
            #expect(editor.hasMarkedText() && draft.submissions == 0)
            editor.insertText("工作", replacementRange: editor.markedRange())
            try await panel.click(search)
            let filter = try #require(search.currentEditor() as? NSTextView)
            #expect(name.currentEditor() == nil && draft.name == "工作")
            filter.insertText("日历", replacementRange: filter.selectedRange())
            try await panel.settle()
            try await panel.click(pencil(host))
            let reopened = try activeName(host, search: search)
            let returned = try #require(reopened.currentEditor() as? NSTextView)
            returned.doCommand(by: #selector(NSResponder.moveToEndOfLine(_:)))
            #expect(search.currentEditor() == nil && search.stringValue == "日历")
            #expect(returned.selectedRange() == NSRange(location: 2, length: 0))
            returned.insertText("组", replacementRange: returned.selectedRange())
            try await panel.click(search)
            let frame = search.convert(search.bounds, to: nil)
            try await panel.click(NSPoint(x: frame.maxX + 10, y: frame.midY))
            #expect(search.stringValue.isEmpty && search.currentEditor() != nil)

            let grid = try #require(views(NSScrollView.self, in: host).first { $0.bounds.height == 154 })
            let rect = grid.convert(grid.bounds, to: nil)
            // Second icon and second swatch relative to the live icon grid.
            try await panel.click(NSPoint(x: rect.minX + 60, y: rect.maxY - 20))
            #expect(draft.icon == .briefcase && draft.iconWrites == 1)
            #expect(search.currentEditor() == nil)
            try await panel.click(pencil(host))
            let beforeTint = try activeName(host, search: search)
            let live = grid.convert(grid.bounds, to: nil)
            try await panel.click(NSPoint(x: live.minX + 45, y: live.minY - 36))
            #expect(draft.tint == .red && draft.tintWrites == 1)
            #expect(beforeTint.currentEditor() == nil)
            try await panel.click(pencil(host))
            let beforeMenu = try activeName(host, search: search)
            let menu = try #require(views(DesktopPickerTrigger.self, in: host).first)
            try await panel.click(menu)
            #expect(panel.menuPresses == 1 && beforeMenu.currentEditor() == nil)
            #expect(draft.submissions == 0 && draft.name == "工作组")
        }
    }

    private struct SettingsFixture: View {
        @Bindable var draft: Draft

        var body: some View {
            VStack(spacing: 16) {
                TextField("Account", text: $draft.name).desktopInput(label: "Account")
                SecureField("Code", text: $draft.code).desktopInput()
                TextEditor(text: $draft.details).frame(height: 72).desktopInput(.multiline)
                Toggle("Enabled", isOn: $draft.enabled).toggleStyle(.switch)
                HStack(spacing: 12) {
                    Button { draft.canceled += 1 } label: {
                        Text("Cancel").frame(width: 120, height: 32).contentShape(.rect)
                    }
                    Button {
                        draft.submissions += 1
                        draft.submitting = true
                    } label: {
                        Text("Save").frame(width: 120, height: 32).contentShape(.rect)
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .frame(width: 420)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func configurationDraftsAndOtherWindowsStayIndependent() async throws {
        let draft = Draft()
        try await withPanel(SettingsFixture(draft: draft)) { panel, host in
            let fields = inputs(in: host)
            let account = try #require(fields.first { !($0 is NSSecureTextField) })
            let code = try #require(fields.first { $0 is NSSecureTextField })
            let multi = try #require(views(NSTextView.self, in: host).first { !$0.isFieldEditor })
            let blank = NSPoint(x: 8, y: 8)
            try await panel.click(account)
            let editor = try #require(account.currentEditor() as? NSTextView)
            editor.insertText("演示", replacementRange: editor.selectedRange())
            editor.setSelectedRange(NSRange(location: 1, length: 1))
            try await withPanel(Fixture(draft: Draft())) { other, _ in
                try await other.click(blank)
                #expect(account.currentEditor() === editor)
                #expect(editor.selectedRange() == NSRange(location: 1, length: 1))
            }
            try await panel.click(blank)
            #expect(account.currentEditor() == nil && draft.name == "演示")
            try await panel.click(code)
            let secure = try #require(code.currentEditor() as? NSTextView)
            secure.insertText("123", replacementRange: secure.selectedRange())
            try await panel.click(blank)
            #expect(code.currentEditor() == nil && draft.code == "123")
            try #require(panel.makeFirstResponder(multi))
            try await panel.settle()
            try #require(panel.firstResponder === multi)
            multi.insertText("行一\n行二", replacementRange: multi.selectedRange())
            try await panel.click(blank)
            #expect(panel.firstResponder !== multi && draft.details == "行一\n行二")
            try await panel.click(account)
            let toggle = try #require(views(NSSwitch.self, in: host).first)
            try await panel.click(toggle)
            #expect(draft.enabled && account.currentEditor() == nil)
            try await panel.click(account)
            try await panel.click(NSPoint(x: host.bounds.midX - 66, y: 40))
            #expect(draft.canceled == 1 && draft.submissions == 0 && account.currentEditor() == nil)
            try await panel.click(account)
            try await panel.click(NSPoint(x: host.bounds.midX + 66, y: 40))
            #expect(draft.submissions == 1 && draft.submitting && account.currentEditor() == nil)
            draft.submitting = false
            try await panel.settle()
            #expect(account.currentEditor() == nil && draft.name == "演示")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func areaKeyboardAndRepeatedPresentations() async throws {
        let draft = Draft()
        for _ in 0..<2 {
            let content = AreaDetailsFields(name: Bindable(draft).name, icon: .constant(.folder),
                tint: .constant(.monochrome), submitting: false, submitName: { draft.submissions += 1 })
                .padding(22).frame(width: 415, height: 480, alignment: .topLeading)
            try await withPanel(content) { panel, host in
                let search = try #require(inputs(in: host).first)
                #expect(inputs(in: host).count == 1)
                let edit = pencil(host, inset: 22)
                try await panel.click(edit)
                let name = try activeName(host, search: search)
                let editor = try #require(name.currentEditor() as? NSTextView)
                editor.selectAll(nil)
                editor.insertText("工作 Draft", replacementRange: editor.selectedRange())
                try await panel.settle()
                editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
                try await panel.settle()
                #expect(name.currentEditor() == nil && draft.name == "工作 Draft")
                // Depending on the user's keyboard navigation setting, Tab
                // also visits the pencil and the category trigger.
                for _ in 0..<2 where search.currentEditor() == nil {
                    #expect(inputs(in: host).count == 1)
                    panel.selectNextKeyView(nil)
                    try await panel.settle()
                }
                let filter = try #require(search.currentEditor() as? NSTextView)
                filter.doCommand(by: #selector(NSResponder.insertBacktab(_:)))
                try await panel.settle()
                // Backtab may reach the category or the pencil, never the locked editor.
                #expect(inputs(in: host).count == 1 && draft.name == "工作 Draft")
                let start = draft.submissions
                try await panel.click(edit)
                let reopened = try activeName(host, search: search)
                let nameRect = reopened.convert(reopened.bounds, to: nil)
                let searchRect = search.convert(search.bounds, to: nil)
                try await panel.click(NSPoint(x: nameRect.midX, y: (nameRect.midY + searchRect.midY) / 2))
                #expect(reopened.currentEditor() == nil && draft.name == "工作 Draft")
                try await panel.click(edit)
                let activeField = try activeName(host, search: search)
                let active = try #require(activeField.currentEditor() as? NSTextView)
                active.insertText("临时", replacementRange: active.selectedRange())
                try await panel.settle()
                #expect(draft.name.contains("临时"))
                let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                NSApplication.shared.sendEvent(escape)
                try await panel.settle()
                #expect(draft.submissions == start && draft.name == "工作 Draft")
                try await panel.click(edit)
                let submitField = try activeName(host, search: search)
                let submit = try #require(submitField.currentEditor() as? NSTextView)
                submit.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try await panel.settle()
                #expect(draft.submissions == start + 1 && inputs(in: host).count == 1)
                try await panel.click(edit)
                _ = try activeName(host, search: search)
            }
        }
        #expect(draft.submissions == 2)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func unfinishedMarkedTextSurvivesInnerClicksAndCommitsOnceOnBlur() async throws {
        let draft = Draft()
        try await withPanel(Fixture(draft: draft)) { panel, host in
            let search = try #require(inputs(in: host).first)
            try await panel.click(pencil(host))
            let name = try activeName(host, search: search)
            let editor = try #require(name.currentEditor() as? NSTextView)
            editor.insertText("计划 ", replacementRange: editor.selectedRange())
            editor.setMarkedText("zhou", selectedRange: NSRange(location: 4, length: 0),
                                 replacementRange: editor.selectedRange())
            let mark = editor.markedRange()
            let rect = name.convert(name.bounds, to: nil)
            try await panel.click(NSPoint(x: rect.minX - 5, y: rect.midY))
            #expect(name.currentEditor() === editor && editor.hasMarkedText() && editor.markedRange() == mark)
            try await panel.click(NSPoint(x: host.bounds.maxX - 5, y: rect.midY))
            #expect(name.currentEditor() == nil)
            #expect(draft.name == "计划 zhou" && draft.submissions == 0)
        }
    }
}
#endif
