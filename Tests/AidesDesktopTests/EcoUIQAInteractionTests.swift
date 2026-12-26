#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension EcoUIQATests {
    @MainActor @Observable fileprivate final class Draft {
        var state: ComponentJSON = .object([:])
    }

    private func controls<T: NSView>(_ type: T.Type, under parent: NSView) -> [T] {
        parent.subviews.flatMap { child in
            if let match = child as? T { return [match] }
            return controls(type, under: child)
        }
    }

    /// Interact only with the hidden local view hierarchy. No system events,
    /// App activation, external AX access, credentials, server or live action.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_INPUT"] != nil))
    func nativeFieldsAndScroll() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_INPUT"]))
        let suite = "eco.interaction." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(localization) {
            for lang in [AppLanguage.english, .simplifiedChinese] {
                localization.language = lang == .english ? .simplifiedChinese : .english
                localization.componentLanguage = lang.rawValue
                for (path, toggle, query) in [("todoist/views/agenda.json", "filters", "search"),
                                              ("bookmarks/views/library.json", "advanced", "query")] {
                    let fixture = try ComponentPreview.Fixture(arguments: [
                        "--component-preview", root.appending(path: path).path, "--component-language", lang.rawValue,
                        "--fixture", root.appending(path: "samples/" + path).path
                    ])
                    try #require(fixture.page.copy.languages.first == lang.rawValue)
                    try await exercise(fixture, toggle: toggle, query: query)
                    print("UIQA keyboard, AX switch, focus, draft and scroll", path, lang.rawValue)
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_INPUT"] != nil))
    func projectFieldsAndScroll() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_INPUT"]))
        for path in ["asana", "trello", "jira"] {
            for lang in ["en", "zh-Hans"] {
                let file = root.appending(path: "project-management/views/" + path + ".json")
                let fixture = try ComponentPreview.Fixture(arguments: [
                    "--component-preview", file.path, "--component-language", lang
                ])
                try #require(fixture.page.copy.languages.first == lang)
                try await exercise(fixture, toggle: "filters", query: "resource")
                print("UIQA keyboard, AX switch, focus, draft and scroll", path, lang)
            }
        }
    }

    private func exercise(_ fixture: ComponentPreview.Fixture, toggle: String, query: String) async throws {
        let draft = Draft()
        draft.state = try #require(fixture.page.content["state"])
        let page = ComponentRenderer(page: fixture.page, data: fixture.displayData,
            state: Binding(get: { draft.state }, set: { draft.state = $0 }),
            perform: { _, _ in Issue.record("Unexpected operation") },
            navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
        let host = NSHostingView(rootView: page.padding().frame(width: 480))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 310))
        let window = NSWindow(contentRect: scroll.bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        scroll.documentView = host
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(80))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let field = try #require(controls(NSTextField.self, under: host).first { $0.isEditable })
        let filter = try #require(controls(NSSwitch.self, under: host).first)
        try #require(filter.isAccessibilityElement() && !draft.state.flag(toggle))
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        editor.keyDown(with: key)
        try await settle()
        #expect(draft.state.text(query) == "x")
        try #require(window.makeFirstResponder(nil))
        #expect(field.currentEditor() == nil)
        _ = filter.accessibilityPerformPress()
        try await settle()
        #expect(draft.state.flag(toggle))
        let delta = host.bounds.height - scroll.contentView.bounds.height
        try #require(delta > 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: delta))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.contentView.bounds.minY > 0)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(scroll.contentView.bounds.minY == 0)
        _ = filter.accessibilityPerformPress()
        try await settle()
        #expect(!draft.state.flag(toggle))
        #expect(draft.state.text(query) == "x")
        #expect(!window.isVisible)
    }
}
#endif
