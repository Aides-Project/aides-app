#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized)
@MainActor
struct DesktopEditableValueTests {
    @Test
    func placeholdersAndSecretsNeverExposeCredentials() {
        #expect(DesktopEditSession.display(" \n", secure: false, language: .simplifiedChinese) == "未设置")
        #expect(DesktopEditSession.display("", secure: true, language: .english) == "Not set")
        let mask = DesktopEditSession.display("synthetic", secure: true, language: .english)
        #expect(mask == "••••••••")
        #expect(mask == DesktopEditSession.display("a", secure: true, language: .simplifiedChinese))
        let original = "  示例\nEmail <test@example.org>"
        #expect(DesktopEditSession.display(original, secure: false, language: .simplifiedChinese) == original)
    }

    @MainActor @Observable fileprivate final class Draft {
        var name = "原稿"
        var lines: [String]?
        var secret = "fixture"
        var opened = 0
        var saves = 0
        var cancels = 0
        var saving = false
        var enlarged = false
    }

    private struct Fixture: View {
        @Bindable var draft: Draft
        var body: some View {
            VStack(spacing: 10) {
                DesktopEditableValue("名称", value: draft.name, onRevert: { [old = draft.name] in
                    draft.name = old
                }) {
                    HStack {
                        Image(systemName: "folder")
                        TextField("名称", text: $draft.name)
                            .labelsHidden()
                            .onSubmit { draft.saves += 1 }
                    }.desktopInput(.name)
                }
                DesktopEditableField("说明", text: Binding(
                    get: { draft.lines?.joined(separator: "\n") ?? "" },
                    set: { draft.lines = $0.components(separatedBy: "\n") }
                ), kind: .multiline, onBegin: { draft.opened += 1 },
                   onRevert: { [old = draft.lines] in draft.lines = old })
                DesktopEditableField("密钥", text: $draft.secret, secure: true)
                Spacer()
                Button("取消") { draft.cancels += 1 }.keyboardShortcut(.cancelAction)
            }
            .environment(\.desktopTypography, DesktopTypography(ui: draft.enlarged ? 20 : 13))
            .environment(\.colorScheme, draft.enlarged ? .dark : .light)
            .environment(\.desktopAccent, DesktopAccent(theme: draft.enlarged ? .study : .sunlitIsle))
            .disabled(draft.saving)
            .padding(20)
            .frame(width: draft.enlarged ? 250 : 375, height: 350)
            .frame(width: 375, height: 350)
        }
    }

    // Exercise AppKit controls and SwiftUI click dispatch in a transparent,
    // nonactivating panel. No system-wide events or real clipboard contents.
    private final class Panel: NSPanel {
        func settle() async throws {
            contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            contentView?.layoutSubtreeIfNeeded()
        }

        func click(x: CGFloat = 341, y: CGFloat, hold: Bool = false) async throws {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                NSApplication.shared.sendEvent(event)
                if hold && kind == .leftMouseDown { try await settle() }
            }
            try await settle()
        }

        func sendKey(confirm: Bool = false) async throws {
            let character = confirm ? "\r" : "\u{1b}"
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: confirm ? 36 : 53))
            NSApplication.shared.sendEvent(event)
            try await settle()
        }

        func button(labeled label: String) -> AnyObject? {
            guard let host = contentView else { return nil }
            var windows: CFTypeRef?
            let app = AXUIElementCreateApplication(getpid())
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(convertPoint(toScreen: .init(x: 340, y: 316)))
            var pending = [host as AnyObject]
            var seen = Set<ObjectIdentifier>()
            while let node = pending.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if node.accessibilityLabel?() == label, node.accessibilityRole?() == .button { return node }
                pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
            return nil
        }

        func hasEditor(_ view: NSView? = nil) -> Bool {
            guard let view = view ?? contentView else { return false }
            if let field = view as? NSTextField, field.isEditable { return true }
            if let text = view as? NSTextView, text.isEditable { return true }
            return view.subviews.contains { hasEditor($0) }
        }
    }

    private func withPanel(_ draft: Draft, _ test: (Panel) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "aides.tests.desktop-edit." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        localization.language = .simplifiedChinese
        try await DesktopLocalization.$shared.withValue(localization) {
            let host = NSHostingView(rootView: Fixture(draft: draft).defaultAppStorage(preferences))
            let panel = Panel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.close() }
            try await panel.settle()
            try await test(panel)
        }
    }

    private func prepareAccessibility() {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func keyboardAndAccessibilityCanActivateThePencil() async throws {
        prepareAccessibility()
        let draft = Draft()
        try await withPanel(draft) { panel in
            panel.selectNextKeyView(nil)
            try await panel.settle()
            #expect(!panel.hasEditor())
            let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
            panel.sendEvent(space)
            try await panel.settle()
            #expect(panel.hasEditor())
            try await panel.click(x: 6, y: 6)
            try #require(!panel.hasEditor())

            let button = try #require(panel.button(labeled: "编辑名称"))
            try #require(button.accessibilityPerformPress?() == true)
            try await panel.settle()
            let editor = try #require(panel.firstResponder as? NSTextView)
            #expect(editor.string == draft.name && draft.saves == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func appearanceChangeKeepsSelectionAndDraftInTheSameEditor() async throws {
        let draft = Draft()
        try await withPanel(draft) { panel in
            try await panel.click(y: 316)
            let editor = try #require(panel.firstResponder as? NSTextView)
            editor.selectAll(nil)
            editor.insertText("中文草稿", replacementRange: editor.selectedRange())
            let range = NSRange(location: 1, length: 2)
            editor.setSelectedRange(range)
            draft.enlarged = true
            try await panel.settle()
            #expect(panel.firstResponder === editor)
            #expect(editor.selectedRange() == range && draft.name == "中文草稿")
            try await panel.click(x: 6, y: 6)
            #expect(!panel.hasEditor() && draft.name == "中文草稿" && draft.saves == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func languageChangesUpdateThePencilWithoutCommittingADraft() async throws {
        prepareAccessibility()
        let draft = Draft()
        try await withPanel(draft) { panel in
            let original = draft.name
            #expect(panel.button(labeled: "编辑名称") != nil)
            try await panel.click(y: 316)
            let editor = try #require(panel.firstResponder as? NSTextView)
            editor.selectAll(nil)
            let typed = "[[1]] 20% 中文"
            editor.insertText(typed, replacementRange: editor.selectedRange())
            let selection = NSRange(location: 1, length: 3)
            editor.setSelectedRange(selection)
            let localization = DesktopLocalization.shared
            localization.language = .english
            try await panel.settle()
            #expect(panel.firstResponder === editor)
            #expect(editor.selectedRange() == selection && draft.name == typed)
            #expect(panel.button(labeled: "Finish editing 名称") != nil)
            #expect(draft.saves == 0 && draft.cancels == 0)
            try await panel.sendKey()
            #expect(!panel.hasEditor() && draft.name == original)
            #expect(panel.button(labeled: "Edit 名称") != nil)
            #expect(draft.saves == 0 && draft.cancels == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func onlyPencilUnlocksAndEachEscapeRestoresItsOwnDraft() async throws {
        let draft = Draft()
        try await withPanel(draft) { panel in
            #expect(!panel.hasEditor())
            try await panel.click(x: 220, y: 316)
            #expect(!panel.hasEditor())
            try await panel.click(y: 316)
            let first = try #require(panel.firstResponder as? NSTextView)
            first.selectAll(nil)
            first.insertText("未保存", replacementRange: first.selectedRange())
            try await withPanel(Draft()) { other in
                try await other.click(x: 6, y: 6)
                #expect(panel.firstResponder === first)
            }
            try await panel.click(x: 6, y: 6)
            #expect(!panel.hasEditor() && draft.saves == 0 && draft.name == "未保存")

            try await panel.click(y: 316)
            let second = try #require(panel.firstResponder as? NSTextView)
            second.selectAll(nil)
            second.insertText("替换", replacementRange: second.selectedRange())
            second.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                                 replacementRange: second.selectedRange())
            try #require(second.hasMarkedText())
            try await panel.sendKey()
            #expect(panel.firstResponder === second && draft.saves == 0 && draft.cancels == 0)
            second.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                                 replacementRange: second.selectedRange())
            try #require(second.hasMarkedText())
            try await panel.sendKey(confirm: true)
            #expect(panel.firstResponder === second && draft.saves == 0 && draft.cancels == 0)
            second.unmarkText()
            try await panel.sendKey()
            #expect(!panel.hasEditor() && draft.name == "未保存" && draft.saves == 0 && draft.cancels == 0)

            try await panel.click(y: 316)
            let submit = try #require(panel.firstResponder as? NSTextView)
            submit.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await panel.settle()
            #expect(draft.saves == 1 && !panel.hasEditor())
            // Blur from the submitted editor can arrive with the next click.
            try await panel.click(y: 316)
            try #require(panel.hasEditor())
            let reopened = try #require(panel.firstResponder as? NSTextView)
            #expect(reopened.string == "未保存" && draft.saves == 1)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func nativeTrackingCanConsumeMouseUpWithoutLeavingTheEditorOpen() async throws {
        let draft = Draft()
        try await withPanel(draft) { panel in
            try await panel.click(y: 316)
            let editor = try #require(panel.firstResponder as? NSTextView)
            editor.selectAll(nil)
            editor.insertText("保留", replacementRange: editor.selectedRange())
            // A native tracking loop can take the mouse-up before local event monitors.
            let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .init(x: 6, y: 6),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApplication.shared.sendEvent(event)
            try await Task.sleep(for: .milliseconds(350))
            try await panel.settle()
            #expect(!panel.hasEditor() && draft.name == "保留" && draft.saves == 0)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func multilineReturnAndSingleClickTransferToSecureEditor() async throws {
        let draft = Draft()
        try await withPanel(draft) { panel in
            try await panel.click(y: 278)
            let first = try #require(panel.firstResponder as? NSTextView)
            first.insertText("临时", replacementRange: first.selectedRange())
            try await panel.settle()
            try #require(draft.lines != nil)
            try await panel.sendKey()
            #expect(draft.lines == nil && !panel.hasEditor())

            try await panel.click(y: 278)
            let editor = try #require(panel.firstResponder as? NSTextView)
            editor.insertText("行一", replacementRange: editor.selectedRange())
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            editor.insertText("行二", replacementRange: editor.selectedRange())
            try await panel.settle()
            #expect(draft.opened == 2 && draft.lines == ["行一", "行二"] && draft.saves == 0)

            // The next pencil is below the native editor, inset and row spacing.
            let bottom = editor.convert(editor.bounds, to: nil).minY
            try await panel.click(y: bottom - 5 - 10 - 14, hold: true)
            let secure = try #require(panel.firstResponder as? NSTextView)
            try #require(secure.delegate is NSSecureTextField)
            secure.selectAll(nil)
            secure.insertText("replacement", replacementRange: secure.selectedRange())
            try await panel.settle()
            try #require(draft.secret == "replacement")
            try await panel.sendKey()
            #expect(draft.secret == "fixture" && !panel.hasEditor())
            try await panel.click(y: 316)
            draft.saving = true
            try await panel.settle()
            draft.saving = false
            try await panel.settle()
            #expect(!panel.hasEditor() && draft.lines == ["行一", "行二"])
        }
    }
}
#endif
