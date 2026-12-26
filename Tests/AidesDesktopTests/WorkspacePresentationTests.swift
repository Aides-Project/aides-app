import AppKit
import Testing
@testable import AidesDesktop

@MainActor
struct WorkspacePresentationTests {
    @Test func onlyOneUnobstructedSceneClaimsEachError() {
        var message: String? = "first"
        let inactive = WorkspacePresentation.claimError(&message, active: false, blocked: false)
        let blocked = WorkspacePresentation.claimError(&message, active: true, blocked: true)
        #expect(inactive == nil && blocked == nil)
        let first = WorkspacePresentation.claimError(&message, active: true, blocked: false)
        #expect(first == "first" && message == nil)
        let duplicate = WorkspacePresentation.claimError(&message, active: true, blocked: false)
        #expect(duplicate == nil)
        message = "second"
        let delayed = WorkspacePresentation.claimError(&message, active: true, blocked: first != nil)
        #expect(delayed == nil && message == "second")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func windowAndResponderStayLocal() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 400, height: 130)
        let first = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        let second = NSWindow(contentRect: rect, styleMask: .titled, backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        second.isReleasedWhenClosed = false
        defer { first.close(); second.close() }
        let owner = WorkspacePresentation()
        owner.window = first
        #expect(owner.accepts(key: first, main: first))
        #expect(owner.accepts(key: nil, main: first))
        #expect(!owner.accepts(key: second, main: first))
        #expect(!owner.accepts(key: nil, main: nil))

        let field = NSTextField(string: "中文 Draft")
        let other = NSTextField(string: "Second")
        let remote = NSTextField(string: "Remote")
        first.contentView?.addSubview(field)
        first.contentView?.addSubview(other)
        second.contentView?.addSubview(remote)
        try #require(first.makeFirstResponder(field))
        try #require(second.makeFirstResponder(remote))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let range = NSRange(location: 1, length: 2)
        editor.setSelectedRange(range)
        let focus = ManagementFocus()
        focus.capture(in: first)
        try #require(first.makeFirstResponder(nil))
        focus.restore(in: first)
        #expect((field.currentEditor() as? NSTextView)?.selectedRange() == range)
        #expect(remote.currentEditor() != nil)
        focus.capture(in: first)
        try #require(first.makeFirstResponder(other))
        focus.restore(in: first)
        #expect(other.currentEditor() != nil)
        focus.capture(in: first)
        try #require(first.makeFirstResponder(nil))
        focus.restore(in: second)
        #expect(field.currentEditor() == nil && other.currentEditor() == nil)
        #expect(remote.currentEditor() != nil)
        #expect(!first.isVisible && !second.isVisible)
    }
}

extension WorkspacePresentationTests {
    @Test func staleAndDuplicateSheetCallbacksCannotNavigate() {
        let original = WorkspaceRouteLease(workspace: UUID(), device: UUID(), reset: 1, connection: 2)
        let next = SettingsHistory.Departure.openArea(UUID(), .dashboard)
        var queue = WorkspaceRouteQueue()
        queue.enqueue(next, lease: original)
        queue.enqueue(.pane(.accounts), lease: original)
        #expect(queue.take(lease: original) == next)
        #expect(queue.take(lease: original) == nil)
        for changed in [
            WorkspaceRouteLease(workspace: UUID(), device: original.device, reset: 1, connection: 2),
            WorkspaceRouteLease(workspace: original.workspace, device: UUID(), reset: 1, connection: 2),
            WorkspaceRouteLease(workspace: original.workspace, device: original.device, reset: 2, connection: 2),
            WorkspaceRouteLease(workspace: original.workspace, device: original.device, reset: 1, connection: 3)
        ] {
            queue.enqueue(next, lease: original)
            #expect(queue.take(lease: changed) == nil)
            #expect(queue.take(lease: original) == nil)
        }
    }
}
