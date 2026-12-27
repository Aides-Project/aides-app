#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Deliver real local events to isolated windows. Calling NSWindow.sendEvent
/// directly would bypass the AppKit stage that receives a modal parent's clicks.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
@MainActor
struct ModalBackdropTests {
    private final class Model: ObservableObject {
        @Published var sheet = false
        @Published var review = false
        @Published var blocked = false
        @Published var drawer = false
        @Published var card = false
        @Published var draft = ""
        @Published var pending = false
        var departures = 0
        var decisions = 0
        var closed = 0
    }

    private struct Fixture: View {
        @ObservedObject var model: Model

        var body: some View {
            ZStack {
                Text("Workspace")
                if model.card {
                    Color.black.opacity(0.2)
                    Text("Settings").frame(width: 420, height: 300)
                        .modalBackdropCard(level: 0) { model.card = false }
                    if model.drawer {
                        Color.black.opacity(0.2)
                        Text("Drawer").frame(width: 200, height: 300)
                            .modalBackdropCard(level: 1) { model.drawer = false }
                    }
                }
            }
            .frame(width: 720, height: 520)
            .sheet(isPresented: $model.sheet, onDismiss: { model.closed += 1 }) {
                TextField("Draft", text: $model.draft).padding()
                    .frame(width: 420, height: 300)
                    .modalBackdropDismiss(disabled: model.blocked) {
                        model.departures += 1
                        if model.draft.isEmpty { model.sheet = false } else { model.pending = true }
                    }
                    .sheet(isPresented: $model.review) {
                        Text("Review").frame(width: 240, height: 160).modalBackdropDismiss()
                    }
                    .sheet(isPresented: $model.pending) {
                        Button("Discard") {
                            model.decisions += 1
                            model.draft = ""
                            model.pending = false
                        }.frame(width: 240, height: 160)
                    }
            }
        }
    }

    private func makeWindow(_ model: Model) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 10, y: 100, width: 720, height: 520),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: Fixture(model: model))
        window.orderBack(nil)
        return window
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(450))
    }

    private let margin = NSPoint(x: 12, y: 12)

    private func send(_ type: NSEvent.EventType, _ window: NSWindow, _ point: NSPoint,
                      count: Int = 1, consumed: Bool = false) throws {
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1))
        if consumed { ModalBackdrop.consume(event) }
        NSApp.sendEvent(event)
    }

    private func click(_ window: NSWindow, _ point: NSPoint, count: Int = 1) throws {
        try send(.leftMouseDown, window, point, count: count)
        try send(.leftMouseUp, window, point, count: count)
    }

    @Test func nativeNestedReviewThenDirtyDraftAndProtectedDecision() async throws {
        let model = Model()
        let window = makeWindow(model)
        defer { window.close() }
        try await settle()
        model.sheet = true
        try await settle()
        let parent = try #require(window.attachedSheet)
        model.review = true
        try await settle()
        let review = try #require(parent.attachedSheet)
        let center = NSPoint(x: review.frame.width / 2, y: review.frame.height / 2)
        try click(review, center)
        #expect(model.review && model.sheet)
        // The area inside the parent but outside its child is also dimmed.
        try click(parent, margin)
        try await settle()
        #expect(!model.review && model.sheet)
        #expect(parent.attachedSheet == nil && model.departures == 0)
        model.blocked = true
        model.draft = "中文 Draft"
        try await settle()
        try click(window, margin)
        #expect(model.departures == 0)
        model.blocked = false
        try await settle()
        try click(window, margin)
        try await settle()
        try #require(parent.attachedSheet != nil && model.pending)
        try click(window, margin)
        try click(parent, margin)
        #expect(model.decisions == 0 && model.departures == 1)
        #expect(model.pending && model.draft == "中文 Draft")
        model.pending = false
        try await settle()
        model.draft = ""
        try await settle()
        try click(window, margin)
        try await settle()
        #expect(model.departures == 2 && model.closed == 1)
        #expect(window.attachedSheet == nil)
    }

    @Test func overlayEdgesAndDrawerExcludeContentAndConsumeDoubleClick() async throws {
        let model = Model()
        let window = makeWindow(model)
        defer { window.close() }
        try await settle()
        model.card = true
        for point in [margin, NSPoint(x: 708, y: 260), NSPoint(x: 360, y: 508), NSPoint(x: 360, y: 12)] {
            model.drawer = true
            try await settle()
            try click(window, NSPoint(x: 280, y: 140))
            #expect(model.drawer)
            try click(window, point)
            try click(window, point, count: 2)
            try await settle()
            #expect(!model.drawer && model.card)
        }
        try click(window, NSPoint(x: 180, y: 140))
        #expect(model.card)
        try click(window, margin)
        #expect(!model.card)
    }

    @Test func dragAcrossWindowsReplacedLayerAndMenuNeverDismiss() async throws {
        let first = Model(), second = Model()
        let a = makeWindow(first), b = makeWindow(second)
        defer { a.close(); b.close() }
        first.card = true
        second.card = true
        try await settle()
        try send(.leftMouseDown, a, margin)
        try send(.leftMouseUp, b, margin)
        try send(.leftMouseDown, a, margin)
        try send(.leftMouseDragged, a, NSPoint(x: 30, y: 30))
        try send(.leftMouseUp, a, margin)
        try send(.leftMouseDown, a, margin, consumed: true)
        try send(.leftMouseUp, a, margin)
        try send(.leftMouseDown, a, NSPoint(x: 360, y: 260))
        try send(.leftMouseUp, a, margin)
        #expect(first.card && second.card)
        try send(.leftMouseDown, a, margin)
        first.card = false
        try await settle()
        first.card = true
        try await settle()
        try send(.leftMouseUp, a, margin)
        #expect(first.card && second.card)
        try click(b, margin)
        #expect(first.card && !second.card)
    }

    @Test func nativeTransientAndInterveningSheetOwnTheGesture() async throws {
        let model = Model()
        let window = makeWindow(model)
        defer { window.close() }
        model.card = true
        try await settle()
        let panel = NSPanel(contentRect: NSRect(x: 200, y: 200, width: 220, height: 130),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        defer { panel.close() }
        window.addChildWindow(panel, ordered: .above)
        panel.orderBack(nil)
        try send(.leftMouseDown, window, margin)
        window.removeChildWindow(panel)
        panel.orderOut(nil)
        try send(.leftMouseUp, window, margin)
        #expect(model.card)

        // Even a system sheet that appears and disappears between down and
        // up invalidates the original layer's gesture.
        try send(.leftMouseDown, window, margin)
        window.beginSheet(panel, completionHandler: nil)
        try await settle()
        try #require(window.attachedSheet === panel)
        window.endSheet(panel)
        try await settle()
        try send(.leftMouseUp, window, margin)
        #expect(model.card)
        try click(window, margin)
        #expect(!model.card)
    }

    @Test func appKitPanelRetainsSourceSelectionAndRetiresCallbacks() async throws {
        let model = Model()
        let window = makeWindow(model)
        let field = NSTextField(string: "中文 Draft")
        field.frame = NSRect(x: 200, y: 190, width: 160, height: 28)
        window.contentView?.addSubview(field)
        defer { window.close() }
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let selection = NSRange(location: 0, length: 2)
        editor.setSelectedRange(selection)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
                            styleMask: .titled, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        window.beginSheet(panel, completionHandler: nil)
        let old = ModalBackdrop.register(sheet: panel) { model.decisions += 1 }
        try await settle()
        try send(.leftMouseDown, window, margin)
        old.invalidate()
        let current = ModalBackdrop.register(sheet: panel) {
            model.closed += 1
            window.endSheet(panel)
        }
        defer { current.invalidate() }
        try send(.leftMouseUp, window, margin)
        #expect(model.decisions == 0 && model.closed == 0)
        try click(window, margin)
        try await settle()
        #expect(model.closed == 1 && window.attachedSheet == nil)
        #expect((field.currentEditor() as? NSTextView)?.selectedRange() == selection)
    }
}
#endif
