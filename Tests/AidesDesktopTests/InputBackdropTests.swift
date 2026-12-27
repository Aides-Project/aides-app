#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// A real trigger, transient window and field editor share the same card.
/// Local monitors only run when events enter through NSApplication.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct InputBackdropTests {
    @MainActor @Observable fileprivate final class State {
        var showing = false
        var choice = 0 { didSet { writes += 1 } }
        var draft = ""
        var writes = 0
        var departures = 0
    }

    private struct Controls: View {
        @Bindable var state: State

        var body: some View {
            VStack(spacing: 12) {
                DesktopActionMenu("操作") {
                    Button("删除", role: .destructive) { state.writes += 1 }
                }
                DesktopPicker("目标", selection: $state.choice, options: [DesktopOption(0, "A"), DesktopOption(1, "B")])
                Button("详情") { state.showing = true }
                    .desktopPopover(isPresented: $state.showing) {
                        Button("发送") { state.writes += 1 }
                    }
                DesktopEditableValue("标题", value: state.draft, initiallyEditing: true, onRevert: {
                    state.writes += 1
                }) {
                    TextField("标题", text: $state.draft).desktopInput().onSubmit { state.writes += 1 }
                }
            }
            .frame(width: 280, height: 300)
        }
    }

    private final class Window: NSPanel {
        var deliveredClicks = 0
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            super.addChildWindow(child, ordered: place)
        }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .leftMouseDown || event.type == .leftMouseUp { deliveredClicks += 1 }
            super.sendEvent(event)
        }
    }

    private let margin = NSPoint(x: 12, y: 12)

    private func window(_ state: State) -> Window {
        _ = NSApplication.shared
        let panel = Window(contentRect: NSRect(x: 60, y: 60, width: 460, height: 480),
                           styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.contentView = NSHostingView(rootView: ZStack {
            Color.black.opacity(0.2)
            Controls(state: state).background(.background)
                .modalBackdropCard(level: 0) { state.departures += 1 }
        }.frame(width: 460, height: 480).environment(\.colorScheme, .dark))
        panel.orderBack(nil)
        return panel
    }

    private func find<T: NSView>(_ type: T.Type, in parent: NSView?) -> T? {
        guard let parent else { return nil }
        if let target = parent as? T { return target }
        for child in parent.subviews {
            if let target = find(type, in: child) { return target }
        }
        return nil
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(320)) }

    private func mouse(_ kind: NSEvent.EventType, in window: NSWindow, at point: NSPoint, count: Int = 1) throws {
        let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        NSApp.sendEvent(event)
    }

    private func click(_ window: NSWindow, at point: NSPoint) throws {
        try mouse(.leftMouseDown, in: window, at: point)
        try mouse(.leftMouseUp, in: window, at: point)
    }

    private func capture(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_TEST_INPUT_BACKDROP_EVIDENCE"] else { return }
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let data = try #require(image.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path, isDirectory: true).appending(path: name + ".png"))
        print("InputBackdrop \(name) parent \(window.sheetParent?.windowNumber ?? window.parent?.windowNumber ?? -1) window \(window.windowNumber)")
    }

    @Test func menusReleaseOnlyTheirWindowAndAllowOrdinaryControlTransfer() async throws {
        let state = State()
        let host = window(state)
        let other = State()
        let unrelated = window(other)
        defer { host.close(); unrelated.close() }
        try await settle()
        let menu = try #require(find(DesktopActionMenuAnchor.self, in: host.contentView))
        let picker = try #require(find(DesktopPickerTrigger.self, in: host.contentView))
        let menuPoint = menu.convert(menu.bounds, to: nil)
        let pickerPoint = picker.convert(picker.bounds, to: nil)
        for point in [menuPoint, pickerPoint] {
            try click(host, at: .init(x: point.midX, y: point.midY))
            let child = try #require(host.childWindows?.first(where: { $0.isVisible }))
            let count = host.deliveredClicks
            let previous = other.departures
            try click(unrelated, at: margin)
            #expect(other.departures == previous + 1 && child.isVisible)
            try capture(child, point == menuPoint ? "action-menu" : "picker")
            try mouse(.leftMouseDown, in: host, at: margin)
            #expect(!child.isVisible)
            #expect(host.deliveredClicks == count)
            try mouse(.leftMouseUp, in: host, at: margin)
            #expect(host.deliveredClicks == count)
            // A double-click can end over a live control once the menu is gone.
            try mouse(.leftMouseDown, in: host, at: margin, count: 2)
            try mouse(.leftMouseUp, in: host, at: margin, count: 2)
            #expect(host.deliveredClicks == count)
            #expect(state.departures == 0 && state.writes == 0)
        }
        try click(host, at: .init(x: menuPoint.midX, y: menuPoint.midY))
        try #require(menu.popup != nil)
        try click(host, at: .init(x: pickerPoint.midX, y: pickerPoint.midY))
        #expect(menu.popup == nil && picker.isAccessibilityExpanded())
        try click(host, at: margin)
        try click(host, at: margin)
        #expect(state.departures == 1 && state.writes == 0)
    }

    @Test func popoverTakesOneBackdropClickWithoutSubmittingOrClosingTheCard() async throws {
        let state = State()
        let host = window(state)
        defer { host.close() }
        try await settle()
        state.showing = true
        // Wait for SwiftUI to attach its window, then exercise the first
        // available click. AppKit may deactivate a transient on focus loss.
        let deadline = ContinuousClock.now + .seconds(1)
        while host.childWindows?.contains(where: { $0.isVisible }) != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        let child = try #require(host.childWindows?.first(where: { $0.isVisible }))
        let count = host.deliveredClicks
        try capture(child, "popover")
        try mouse(.leftMouseDown, in: host, at: margin)
        #expect(host.deliveredClicks == count)
        try mouse(.leftMouseUp, in: host, at: margin)
        try await settle()
        #expect(!state.showing && !child.isVisible)
        #expect(host.deliveredClicks == count)
        #expect(state.departures == 0 && state.writes == 0)
        try click(host, at: margin)
        #expect(state.departures == 1 && state.writes == 0)
    }

    @Test func pickerInsideSheetOwnsTheClickOnItsAncestorWindow() async throws {
        let outer = State(), inner = State()
        let host = window(outer)
        let sheet = Window(contentRect: NSRect(x: 0, y: 0, width: 280, height: 300),
                           styleMask: .titled, backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.alphaValue = 0
        sheet.contentView = NSHostingView(rootView: Controls(state: inner)
            .background(.background)
            .modalBackdropDismiss { inner.departures += 1 })
        defer { host.endSheet(sheet); sheet.close(); host.close() }
        host.beginSheet(sheet, completionHandler: nil)
        try await settle()
        try #require(host.attachedSheet === sheet)
        let picker = try #require(find(DesktopPickerTrigger.self, in: sheet.contentView))
        let rect = picker.convert(picker.bounds, to: nil)
        try click(sheet, at: .init(x: rect.midX, y: rect.midY))
        try #require(picker.isAccessibilityExpanded())
        let count = host.deliveredClicks
        try capture(sheet, "parent-sheet")
        try click(host, at: margin)
        #expect(!picker.isAccessibilityExpanded())
        #expect(host.deliveredClicks == count && inner.departures == 0)
        try click(host, at: margin)
        #expect(inner.departures == 1 && inner.writes == 0)
        #expect(outer.departures == 0 && outer.writes == 0)
    }

    @Test func backdropProtectsMarkedTextSelectionAndDraftButContentStillBlurs() async throws {
        let state = State()
        let host = window(state)
        defer { host.close() }
        try await settle()
        let field = try #require(find(NSTextField.self, in: host.contentView))
        try #require(host.makeFirstResponder(field))
        try await settle()
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("计划 ", replacementRange: editor.selectedRange())
        editor.setMarkedText("zhou", selectedRange: .init(location: 4, length: 0),
                             replacementRange: editor.selectedRange())
        let mark = editor.markedRange()
        try #require(editor.hasMarkedText())
        let count = host.deliveredClicks
        try capture(host, "composition")
        try click(host, at: margin)
        try await settle()
        #expect(host.deliveredClicks == count)
        #expect(field.currentEditor() === editor && editor.hasMarkedText() && editor.markedRange() == mark)
        #expect(state.departures == 0 && state.writes == 0)
        editor.insertText("周", replacementRange: mark)
        let selection = NSRange(location: 0, length: 2)
        editor.setSelectedRange(selection)
        try click(host, at: margin)
        try await settle()
        #expect(field.currentEditor() === editor && editor.selectedRange() == selection)
        #expect(state.departures == 1 && state.writes == 0 && state.draft == "计划 周")
        try click(host, at: .init(x: 100, y: 100))
        try await settle()
        #expect(field.currentEditor() == nil)
        #expect(state.departures == 1 && state.writes == 0 && state.draft == "计划 周")
    }
}
#endif
