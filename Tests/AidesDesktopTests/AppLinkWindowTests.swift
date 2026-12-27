#if DEBUG
import AppKit
import Testing
@testable import AidesDesktop

/// Only the presentation anchor is exercised. No browser or sign-in is started.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
struct AppLinkWindowTests {
    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 30, y: 120, width: 600, height: 360),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        return window
    }

    @Test func hostReplyCannotReanchorToAnotherSceneOrCoverANewerDecision() async throws {
        let original = window()
        let other = window()
        defer { original.close(); other.close() }
        let owner = WorkspacePresentation()
        let missing = AppLinkBrowser.Presentation(owner)
        owner.window = original
        let request = AppLinkBrowser.Presentation(owner)
        await Task.yield()
        #expect(missing.window == nil && request.window === original)
        owner.window = other
        #expect(request.window == nil)
        let second = AppLinkBrowser.Presentation(owner)
        let decision = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
                               styleMask: .titled, backing: .buffered, defer: false)
        decision.isReleasedWhenClosed = false
        defer { decision.close() }
        other.beginSheet(decision, completionHandler: nil)
        try await Task.sleep(for: .milliseconds(450))
        #expect(other.attachedSheet === decision && second.window == nil)
        other.endSheet(decision, returnCode: .cancel)
        try await Task.sleep(for: .milliseconds(450))
        other.orderOut(nil)
        #expect(second.window == nil)
    }
}
#endif
