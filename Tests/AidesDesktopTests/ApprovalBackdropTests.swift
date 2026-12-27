#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Use native sheet windows, including the production nil-to-deny bindings.
/// Sending a complete click to NSApp also exercises the parent event monitor.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_MODAL_BACKDROP"] == "1"))
struct ApprovalBackdropTests {
    private final class Probe: ObservableObject {
        @Published var presented = false
        @Published var blocked = false
        @Published var pending: ComponentJSON? = .object([
            "approval": .string(UUID().uuidString), "summary": .string("Synthetic approval")
        ])
        var actions = 0
        var returned = 0
        var dismissed = 0
    }

    private struct Host<Content: View>: View {
        @ObservedObject var probe: Probe
        let makeSheet: (Binding<ComponentJSON?>, Bool) -> Content

        var body: some View {
            ZStack {
                Color.clear.contentShape(.rect).onTapGesture { probe.actions += 1 }
                Color.clear.frame(width: 200, height: 120)
                    .modalBackdropCard(level: 0) { probe.actions += 1 }
            }
            .frame(width: 1080, height: 840)
            .sheet(isPresented: $probe.presented, onDismiss: { probe.dismissed += 1 }) {
                makeSheet($probe.pending, probe.blocked)
                    .onChange(of: probe.pending) { if probe.pending == nil { probe.presented = false } }
            }
        }
    }

    private func show<Content: View>(_ probe: Probe,
        @ViewBuilder sheet: @escaping (Binding<ComponentJSON?>, Bool) -> Content
    ) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 8, y: 8, width: 1080, height: 840),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: Host(probe: probe, makeSheet: sheet))
        window.orderBack(nil)
        do {
            try await settle()
            probe.presented = true
            try await settle()
            try #require(window.attachedSheet != nil)
            return window
        } catch {
            window.close()
            throw error
        }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(500))
    }

    private func send(_ kind: NSEvent.EventType, _ window: NSWindow) throws {
        let event = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: 6, y: 6),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        NSApp.sendEvent(event)
    }

    private func click(_ window: NSWindow) async throws {
        try send(.leftMouseDown, window)
        try send(.leftMouseUp, window)
        try await settle()
    }

    @Test func mandatoryServiceAndComponentDecisionsKeepTheirBindings() async throws {
        let prompt = ServiceApprovalPrompt(id: UUID(), operationID: UUID(), provider: "Fixture", account: "Test",
            tool: "send", message: "Synthetic", question: "Approve?", choices: [
                ServiceApprovalChoice(id: "yes", label: "Send", persistent: false, denies: false),
                ServiceApprovalChoice(id: "no", label: "Deny", persistent: false, denies: true)
            ], expiresAt: .now.addingTimeInterval(300))
        for service in [true, false] {
            let probe = Probe()
            let window = try await show(probe) { _, _ in
                if service {
                    ServiceApprovalSheet(prompt: prompt) { _ in probe.actions += 1 }
                        .interactiveDismissDisabled()
                } else {
                    ComponentApprovalSheet(source: "Test", summary: "Pending", detail: nil) { _ in
                        probe.actions += 1
                    }
                    .interactiveDismissDisabled()
                }
            }
            defer { window.close() }
            let sheet = try #require(window.attachedSheet)
            try await click(window)
            #expect(window.attachedSheet === sheet && probe.presented)
            #expect(probe.dismissed == 0 && probe.actions == 0)
        }
    }

    @Test func dashboardReturnsToPendingWithoutResolvingOrClosingParent() async throws {
        let probe = Probe()
        let window = try await show(probe) { waiting, _ in
            if let approval = waiting.wrappedValue {
                ComponentApprovalSheet(source: "Test", approval: approval, waiting: waiting) { _, _ in
                    probe.actions += 1
                }
                .interactiveDismissDisabled()
                .id(approval.text("approval"))
            }
        }
        defer { window.close() }
        let sheet = try #require(window.attachedSheet)
        try await click(sheet)
        #expect(probe.presented && probe.pending != nil)
        try await click(window)
        #expect(window.attachedSheet == nil && probe.pending == nil && !probe.presented)
        #expect(probe.dismissed == 1 && probe.actions == 0)
    }

    @Test func activityExitWaitsForEnabledReviewAndNeverDecides() async throws {
        let probe = Probe()
        probe.blocked = true
        let window = try await show(probe) { _, blocked in
            ComponentApprovalSheet(source: "Test", summary: "Review", detail: nil, cancelEffect: .leavePending) { choice in
                guard choice == nil else { probe.actions += 1; return }
                probe.returned += 1
                probe.presented = false
            }.disabled(blocked)
        }
        defer { window.close() }
        let sheet = try #require(window.attachedSheet)
        try await click(window)
        #expect(window.attachedSheet === sheet && probe.returned == 0)
        probe.blocked = false
        try await settle()
        try await click(window)
        #expect(window.attachedSheet == nil && probe.returned == 1 && probe.dismissed == 1)
        #expect(probe.actions == 0 && probe.pending != nil)
    }
}
#endif
