#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_RENDER"] == "1"))
struct ChatFollowUpNativeTests {
    private func mount(_ content: some View, width: CGFloat, height: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let root = content.frame(width: width, height: height)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: root)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.orderBack(nil)
        return window
    }

    private func element(_ id: String, in window: NSWindow) async throws -> AnyObject {
        let host = try #require(window.contentView)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
            var pending: [AnyObject] = [host]
            var seen = Set<ObjectIdentifier>()
            while let item = pending.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                if item.accessibilityIdentifier?() == id, let bounds = item.accessibilityFrame?(), !bounds.isEmpty {
                    return item
                }
                pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        } while ContinuousClock.now < deadline
        throw FixtureFailure.missing(id)
    }

    private enum FixtureFailure: Error { case missing(String) }

    // Send only to this test window. No event taps or system-wide clicks.
    private func click(_ id: String, in window: NSWindow) async throws {
        let item = try await element("chat-follow-up-" + id, in: window)
        let bounds = try #require(item.accessibilityFrame?())
        let point = window.convertPoint(fromScreen: NSPoint(x: bounds.midX, y: bounds.midY))
        try #require(window.contentLayoutRect.contains(point))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(60))
    }

    @Test func pressingEachButtonDoesOnlyItsOwnAction() async throws {
        for mode in ChatFollowUpMode.allCases {
            var submissions = [ChatFollowUpMode]()
            var stops = 0
            let group = ChatFollowUpButtons(mode: mode, canSend: true, canStop: true,
                send: { submissions.append($0) }, stop: { stops += 1 })
            let window = mount(group, width: 270, height: 68)
            defer { window.close() }
            for id in ["send", "alternate", "send"] { try await click(id, in: window) }
            #expect(submissions == [mode, mode.other, mode])
            #expect(stops == 0)
            try await click("stop", in: window)
            #expect(stops == 1)
            #expect(submissions.count == 3)
        }
    }

    @Test func cloudConfirmationIsSeparateAndExpires() async throws {
        let scene = try ChatFollowUpTests.Scenario(cloud: true)
        let workspace = Workspace(preview: true)
        let session = try #require(ChatSession(workspace))
        let review = try #require(ChatFollowUpReview(target: scene.target, mode: .queue,
            text: "Check this separately.", session: session))
        for (current, button) in [(true, "cancel"), (true, "approve"), (false, "approve")] {
            var results = [Bool]()
            let content = ChatFollowUpReviewSheet(review: review, current: current) { results.append($0) }
            let window = mount(content, width: 520, height: 450)
            defer { window.close() }
            try await click(button, in: window)
            #expect(results == (current ? [button == "approve"] : []))
        }
    }

    @Test func segmentedControlStoresChoiceAcrossSettingsWindows() async throws {
        let suite = "AidesDesktopTests.followup-settings." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: store)
        try await DesktopLocalization.$shared.withValue(language) {
            for narrow in [false, true] {
                language.language = narrow ? .simplifiedChinese : .english
                let content = ChatFollowUpSettings().padding(12)
                    .environment(\.desktopTypography, DesktopTypography(ui: narrow ? 20 : 13, code: 16, content: 18))
                    .environment(\.colorScheme, narrow ? .dark : .light)
                    .defaultAppStorage(store)
                let window = mount(content, width: narrow ? 295 : 630, height: 240)
                defer { window.close() }
                _ = try await element("settings-follow-up-behavior", in: window)
                let root = try #require(window.contentView)
                var descendants: [NSView] = [root]
                var selector: NSSegmentedControl?
                while let view = descendants.popLast() {
                    if let picker = view as? NSSegmentedControl { selector = picker; break }
                    descendants += view.subviews
                }
                let picker = try #require(selector)
                try #require(picker.segmentCount == 2)
                #expect(picker.selectedSegment == (narrow ? 0 : 1))
                #expect(picker.label(forSegment: 0) == (narrow ? "排队" : "Queue"))
                #expect(picker.label(forSegment: 1) == (narrow ? "追加" : "Steer"))
                let frame = picker.convert(picker.bounds, to: root)
                #expect(root.bounds.contains(frame))
                if narrow { #expect(frame.minX < root.bounds.midX) }
                else { #expect(frame.minX > root.bounds.midX) }
                picker.selectedSegment = narrow ? 1 : 0
                try #require(picker.sendAction(picker.action, to: picker.target))
                try await Task.sleep(for: .milliseconds(80))
                #expect(store.string(forKey: ChatFollowUpMode.preferenceKey) == (narrow ? "steer" : "queue"))
            }
        }
    }
}
#endif
