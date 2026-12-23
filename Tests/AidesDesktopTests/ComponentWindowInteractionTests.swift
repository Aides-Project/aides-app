#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ComponentWindowInteractionTests {
    @MainActor @Observable fileprivate final class Form {
        var fields: ComponentJSON = .object([:])
        var actions = [String]()
    }

    private func controls<T: NSView>(_ target: T.Type, in parent: NSView) -> [T] {
        parent.subviews.flatMap { view in
            if let control = view as? T { return [control] }
            return controls(target, in: view)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WINDOW_MATRIX"] != nil))
    func dynamicGroupKeepsDraftAcrossNativeSwitchChanges() async throws {
        let group: ComponentJSON = .object(["type": .string("group"), "visibleWhen": .string("compose"), "children": .array([
            .object(["type": .string("input"), "id": .string("title"), "title": .string("@l10n:title")]),
            .object(["type": .string("input"), "id": .string("subject"), "title": .string("@l10n:subject")])
        ])])
        let copy = ComponentJSON.object(["editor": .string("Editor"), "compose": .string("Compose"),
                                         "subject": .string("Subject"), "title": .string("Title")])
        let page = try ComponentPage(.object(["presentationVersion": .number(4), "title": .string("@l10n:editor"), "layout": .array([
            .object(["type": .string("toggle"), "id": .string("compose"), "title": .string("@l10n:compose")]),
            group
        ])]), tables: ["en": copy], preferences: ["en"])
        let form = Form()
        let body = ComponentRenderer(page: page, data: [:],
            state: Binding(get: { form.fields }, set: { form.fields = $0 }),
            perform: { action, _ in form.actions.append(action) }, navigate: { form.actions.append($0) })
        let host = NSHostingView(rootView: body.padding().frame(width: 380))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
        }
        try await settle()
        let toggle = try #require(controls(NSSwitch.self, in: host).first)
        #expect(toggle.isAccessibilityElement() && toggle.state == .off)
        #expect(controls(NSTextField.self, in: host).isEmpty)
        _ = toggle.accessibilityPerformPress()
        try await settle()
        #expect(form.fields.flag("compose"))
        let fields = controls(NSTextField.self, in: host)
        try #require(fields.count == 2)
        try #require(window.makeFirstResponder(fields[0]))
        let editor = try #require(fields[0].currentEditor() as? NSTextView)
        // Deliver a key only to this hidden field editor. Never post to NSApp
        // or the system event stream.
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "x", charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        editor.keyDown(with: event)
        try await settle()
        #expect(form.fields.text("title") == "x")
        try #require(window.makeFirstResponder(fields[1]))
        #expect(fields[1].currentEditor() != nil)
        _ = toggle.accessibilityPerformPress()
        try await settle()
        #expect(controls(NSTextField.self, in: host).isEmpty)
        _ = toggle.accessibilityPerformPress()
        try await settle()
        #expect(controls(NSTextField.self, in: host).first?.stringValue == "x")
        #expect(form.actions.isEmpty && !window.isVisible)
    }
}
#endif
