import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct AreaFeatureNavigationTests {
    @Test func repeatedVisitsKeepTheExactEditorAndDraft() throws {
        let id = UUID().uuidString
        let generation = UUID().uuidString
        let adding = ContextPage.installation(.init(id: id, generation: generation, adding: true))
        let joined = ContextPage.installation(.init(id: id, generation: generation))
        let updated = ContextPage.installation(.init(id: id, generation: UUID().uuidString))
        #expect(adding.displays(joined))
        #expect(!adding.displays(updated))
        #expect(!adding.displays(.installation(.init(id: UUID().uuidString, generation: generation))))
        #expect(!ContextPage.projectComponents.displays(joined))

        var history = ManagementHistory(entry: ContextPage.components)
        #expect(history.leave(.page(joined), available: { _ in true }) == true)
        history.offset = 240
        history.dirty = true
        #expect(history.leave(.page(joined), available: { _ in true }) == false)
        #expect(history.pending == nil && history.dirty && history.offset == 240)
        #expect(history.leave(.page(updated), available: { _ in true }) == false)
        #expect(history.pending == .page(updated))
        #expect(history.leave(.page(updated), discarding: true, available: { _ in false }) == false)
        #expect(history.page == joined && history.dirty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FEATURES"] == "1"))
    func nativeDoubleClickOnlyRequestsOneFeatureJump() async throws {
        _ = NSApplication.shared
        let target = ContextPage.installation(.init(id: UUID().uuidString, generation: UUID().uuidString))
        var history = ManagementHistory(entry: ContextPage.components)
        var visits = 0
        var jumps = 0
        func navigate() {
            if history.leave(.page(target), available: { _ in true }) { visits += 1 }
        }
        let root = Button(action: navigate) {
            Text("Fixture").frame(width: 160, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(true, interactions: .activate)
        .modifier(AreaFeatureShortcut {
            navigate()
            jumps += 1
        })
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        let start = ProcessInfo.processInfo.systemUptime
        for count in [1, 2] {
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: 80, y: 22),
                    modifierFlags: [], timestamp: start + 0.03 * Double(count), windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(visits == 1)
            #expect(jumps == count - 1)
            #expect(history.page == target)
        }
        let back = try #require(history.target(.back, available: { _ in true }))
        #expect(history.leave(back, available: { _ in true }) == true)
        #expect(history.page == .components)
        #expect(history.target(.back, available: { _ in true }) == nil)
    }
}
