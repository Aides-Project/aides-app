import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatSidebarCursorTests {
    @Observable @MainActor
    fileprivate final class State {
        var width: CGFloat = 300
        var collapsed = false
    }

    // Keep the isolated test process in the background, even on a locked desktop.
    private final class CursorWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private struct Panel: View {
        let state: State
        let size: ChatSidebarSize

        var body: some View {
            Color.clear.frame(width: state.width)
                .overlay(alignment: .trailing) {
                    ChatSidebarDivider(width: state.width, size: size, resize: { state.width = $0 },
                                       collapse: { state.collapsed = true })
                        .offset(x: 6)
                }
                .frame(width: 800, height: 200, alignment: .leading)
                .environment(\.appearsActive, true)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_SIDEBAR_CURSOR"] == "1"))
    func nativeHoverDragReleaseAndCancellation() async throws {
        let app = NSApplication.shared
        let previousCursor = NSCursor.current
        let state = State()
        let size = ChatSidebarSize(windowWidth: 800)
        let host = NSHostingView(rootView: Panel(state: state, size: size))
        let window = CursorWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 200),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        defer {
            window.close()
            previousCursor.set()
        }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let grip = try #require(host.hitTest(NSPoint(x: state.width, y: 100)) as? ChatSidebarResizeView)
        #expect(grip.bounds.width == 12)
        #expect(grip.bounds.height == 200)
        #expect(host.hitTest(NSPoint(x: 295, y: 1)) === grip)
        #expect(host.hitTest(NSPoint(x: 305, y: 199)) === grip)
        #expect(host.hitTest(NSPoint(x: 307, y: 100)) !== grip)

        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 100),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }

        // Exercise the mounted control directly so this regression can run without
        // moving the system pointer or making the test runner the frontmost app.
        grip.updateTrackingAreas()
        let tracking = try #require(grip.trackingAreas.first { $0.owner as? ChatSidebarResizeView === grip })
        #expect(tracking.options.contains([.mouseEnteredAndExited, .cursorUpdate]))
        #expect(tracking.rect == grip.bounds)
        NSCursor.arrow.set()
        grip.mouseEntered(with: try event(.mouseMoved, 300))
        #expect(NSCursor.current === NSCursor.columnResize)
        grip.mouseDown(with: try event(.leftMouseDown, 300))
        grip.mouseUp(with: try event(.leftMouseUp, 300))
        #expect(NSCursor.current === NSCursor.columnResize)
        grip.mouseExited(with: try event(.mouseMoved, 310))
        #expect(NSCursor.current === NSCursor.arrow)

        grip.mouseDown(with: try event(.leftMouseDown, 300))
        grip.mouseDragged(with: try event(.leftMouseDragged, 650))
        grip.mouseExited(with: try event(.mouseMoved, 650))
        #expect(state.width == size.maximum)
        #expect(NSCursor.current === NSCursor.columnResize)
        // A SwiftUI overlay's visibleRect can extend into the whole Dashboard.
        // The release point is inside the window but far outside the divider.
        grip.mouseUp(with: try event(.leftMouseUp, 650))
        #expect(NSCursor.current === NSCursor.arrow)
        try await Task.sleep(for: .milliseconds(100))

        grip.mouseDown(with: try event(.leftMouseDown, state.width))
        grip.mouseDragged(with: try event(.leftMouseDragged, 90))
        #expect(state.width == size.minimum)
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        app.sendEvent(escape)
        #expect(NSCursor.current === NSCursor.arrow)
        grip.mouseUp(with: try event(.leftMouseUp, 90))
        #expect(state.width == size.maximum)
        #expect(!state.collapsed)

        grip.mouseDown(with: try event(.leftMouseDown, state.width))
        grip.mouseDragged(with: try event(.leftMouseDragged, 90))
        #expect(state.width == size.minimum)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(NSCursor.current === NSCursor.arrow)
        grip.mouseUp(with: try event(.leftMouseUp, 90))
        #expect(state.width == size.maximum)
        #expect(!state.collapsed)
    }
}
