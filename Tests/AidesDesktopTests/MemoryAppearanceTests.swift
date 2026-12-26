#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct MemoryAppearanceTests {
    @MainActor @Observable fileprivate final class Fixture {
        var editor = MemorySettingsEditor()
        var filter = "会议"
    }

    @Test func reloadAndLateFieldEventsCannotOverwriteAnotherDraftOrNewVersion() throws {
        let state = Fixture()
        let binding = Binding(get: { state.editor }, set: { state.editor = $0 })
        let first = ContextNote(scope: .global, value: "First")
        var second = ContextNote(scope: .global, value: "Second")
        let settings = MemorySettings(revision: 1, notes: [first, second], disabled: [])
        state.editor.receive(settings)
        state.editor.navigate(.edit(first.id))
        let oldText = binding.noteField(\.value, for: first)
        oldText.wrappedValue = "Local edit"
        state.editor.receive(settings)
        #expect(state.editor.dirty && oldText.wrappedValue == "Local edit")
        state.editor.navigate(.edit(second.id), discarding: true)
        oldText.wrappedValue = "Late change"
        #expect(state.editor.draft?.value == "Second")
        let oldTopic = binding.noteField(\.topic, for: second)
        let oldEligibility = binding.noteField(\.eligible, for: second)
        second.version += 1
        second.topic = "Other device"
        state.editor.receive(MemorySettings(revision: 2, notes: [second], disabled: []))
        try #require(state.editor.conflict)
        state.editor.resolveConflict(keepDraft: false)
        oldTopic.wrappedValue = "Late change"
        oldEligibility.wrappedValue = true
        #expect(state.editor.draft?.topic == "Other device")
        #expect(state.editor.draft?.eligible == false && !state.editor.dirty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_AREA_FOCUS"] == "1"))
    func clearingSearchRestoresFocusWithoutChangingAnEdit() async throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        fixture.editor.navigate(.add(.fact))
        fixture.editor.draft?.value = "Unsaved"
        let search = MemorySettingsSearch(search: Binding(get: { fixture.filter }, set: { fixture.filter = $0 }))
            .frame(width: 300, height: 48)
        let host = NSHostingView(rootView: search)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 285, y: 24),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            NSApplication.shared.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.filter.isEmpty)
        #expect(panel.firstResponder is NSTextView)
        #expect(fixture.editor.draft?.value == "Unsaved" && fixture.editor.dirty)
    }
}
#endif
