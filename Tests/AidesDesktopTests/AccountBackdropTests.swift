#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct AccountBackdropTests {
    private final class State: ObservableObject {
        @Published var parent = false
        @Published var child = false
        @Published var busy = false
        @Published var draft = ""
        @Published var pending = false
        var inlineAttempts = 0
        var parentAttempts = 0
        var requests = 0
        var dismissed = 0
        var changes = 0
    }

    private struct EditorFixture: View {
        @ObservedObject var state: State

        var body: some View {
            Text("Workspace").frame(width: 800, height: 660)
                .sheet(isPresented: $state.parent) {
                    Text("Inline editor").frame(width: 480, height: 400)
                        .accountEditorExit(inline: true, blocked: false, dirty: false) { state.inlineAttempts += 1 }
                        .modalBackdropDismiss { state.parentAttempts += 1 }
                        .sheet(isPresented: $state.child, onDismiss: { state.dismissed += 1 }) {
                            TextField("Name", text: $state.draft).frame(width: 320, height: 220)
                                .accountEditorExit(blocked: state.busy || state.pending, dirty: !state.draft.isEmpty) {
                                    state.requests += 1
                                    if state.draft.isEmpty { state.child = false }
                                    else { state.pending = true }
                                }
                                .alert("Discard?", isPresented: $state.pending) {
                                    Button("Keep", role: .cancel) {}
                                    Button("Discard", role: .destructive) { state.changes += 1 }
                                }
                        }
                }
        }
    }

    private func clickMargin(_ window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 12, y: 12),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApp.sendEvent(event)
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    @Test func embeddedEditorDoesNotCaptureParentOrBypassChildGuard() async throws {
        _ = NSApplication.shared
        let state = State()
        let window = NSWindow(contentRect: NSRect(x: 10, y: 60, width: 800, height: 660),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: EditorFixture(state: state))
        window.orderBack(nil)
        defer { window.close() }
        try await settle()
        state.parent = true
        try await settle()
        let parent = try #require(window.attachedSheet)
        state.child = true
        state.busy = true
        try await settle()
        let editor = try #require(parent.attachedSheet)
        try clickMargin(parent)
        #expect(state.requests == 0 && state.parentAttempts == 0)
        state.busy = false
        state.draft = "未保存"
        try await settle()
        try clickMargin(window)
        try await settle()
        try #require(state.pending && state.requests == 1)
        try clickMargin(parent)
        try clickMargin(window)
        #expect(state.pending && state.changes == 0 && state.requests == 1)
        #expect(state.draft == "未保存" && parent.attachedSheet === editor)
        state.pending = false
        state.draft = ""
        try await settle()
        try clickMargin(parent)
        try await settle()
        #expect(state.dismissed == 1 && state.requests == 2 && !state.child)
        #expect(state.parent && state.parentAttempts == 0 && parent.attachedSheet == nil)
        try clickMargin(window)
        #expect(state.inlineAttempts == 0 && state.parentAttempts == 1 && state.changes == 0)
    }
}
#endif
