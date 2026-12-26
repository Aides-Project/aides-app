#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaInputFocusTests {
    @MainActor @Observable fileprivate final class Draft {
        var name = ""
        var submitting = false
        var submissions = 0
    }

    private struct Fixture: View {
        @Bindable var draft: Draft

        var body: some View {
            Form {
                AreaDetailsFields(name: $draft.name, icon: .constant(.folder), tint: .constant(.monochrome),
                                  submitting: draft.submitting, submitName: { draft.submissions += 1 })
            }
            .formStyle(.grouped)
            .frame(width: 520, height: 480)
        }
    }

    private func inputs(in view: NSView) -> [NSTextField] {
        if let field = view as? NSTextField, field.isEditable { return [field] }
        return view.subviews.flatMap { inputs(in: $0) }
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
            window.contentView = host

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
            let fields = inputs(in: host).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
            try #require(fields.count == 2)
            let name = fields[0], search = fields[1]
            try #require(window.makeFirstResponder(name))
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

            try #require(window.makeFirstResponder(name))
            try await settle()
            try #require(window.makeFirstResponder(search))
            let filter = try #require(search.currentEditor() as? NSTextView)
            filter.insertText("book", replacementRange: NSRange(location: 0, length: 0))
            try await settle()
            #expect(search.currentEditor() === filter)
            try await click(blank)
            #expect(search.currentEditor() == nil)
            #expect(search.stringValue == "book")
            #expect(name.stringValue == "Draft" && draft.submissions == 0)

            draft.submitting = true
            try await settle()
            #expect(!name.isEnabled)
            draft.submitting = false
            try await settle()
            #expect(name.isEnabled && name.currentEditor() == nil)
            #expect(!window.isVisible)
        }
    }
}
#endif
