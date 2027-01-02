#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Use native sheet windows with the production cancellation policies.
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

    private func capture(_ sheet: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_TEST_APPROVAL_EVIDENCE"] else { return }
        let body = try #require(sheet.contentView)
        body.layoutSubtreeIfNeeded()
        let image = try #require(body.bitmapImageRepForCachingDisplay(in: body.bounds))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        body.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            body.bounds.fill()
            body.displayIgnoringOpacity(body.bounds, in: context)
        }
        NSGraphicsContext.restoreGraphicsState()
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: URL(filePath: path).appending(path: name + ".png"), options: .atomic)
        print("ApprovalBackdrop \(name) parent=\(sheet.sheetParent?.windowNumber ?? -1) sheet=\(sheet.windowNumber)")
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
            try capture(sheet, service ? "service-required" : "component-required")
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
        try capture(sheet, "dashboard-pending")
        try send(.leftMouseDown, window)
        let replacement = ComponentJSON.object(["approval": .string(UUID().uuidString), "summary": .string("Next")])
        probe.pending = replacement
        try await settle()
        try send(.leftMouseUp, window)
        try await settle()
        #expect(probe.pending == replacement && probe.dismissed == 0 && probe.actions == 0)
        try await click(window)
        #expect(window.attachedSheet == nil && probe.pending == nil && !probe.presented)
        #expect(probe.dismissed == 1 && probe.actions == 0)
    }

    @Test func pendingReviewExitWaitsForEnabledReviewAndNeverDecides() async throws {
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

    @Test func homeOpensJustTheSelectedReviewAndClosingDoesNotDecide() async throws {
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for action in ["cancel", "escape", "deny", "allow"] {
            let host = PageApprovalFixture(project: action == "deny" ? nil : UUID())
            let approval = try host.open()
            #expect(host.requests.isEmpty)
            let probe = Probe()
            let window = try await show(probe) { _, _ in HomeComponentReview(approval: approval) }
            defer { window.close() }
            let sheet = try #require(window.attachedSheet)
            let view = try #require(sheet.contentView)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            var buttons = [String: AnyObject]()
            repeat {
                try await Task.sleep(for: .milliseconds(50))
                view.layoutSubtreeIfNeeded()
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = view.accessibilityHitTest(sheet.convertPoint(toScreen: .init(x: 20, y: 20)))
                var pending: [AnyObject] = [view]
                var seen = Set<ObjectIdentifier>()
                buttons.removeAll()
                while let node = pending.popLast(), seen.count < 600 {
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    if let id = node.accessibilityIdentifier?(), id.hasPrefix("component-review-"),
                       let frame = node.accessibilityFrame?(), !frame.isEmpty,
                       sheet.contentLayoutRect.contains(sheet.convertFromScreen(frame)) {
                        buttons[id] = node
                    }
                    pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
            } while buttons.count != 3 && ContinuousClock.now < deadline
            try #require(approval.review != nil && buttons.count == 3)
            #expect(host.actions == ["catalog", "approve"] && host.decisions.isEmpty)
            try capture(sheet, "home-review-" + action)
            if action == "escape" {
                let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                sheet.sendEvent(escape)
            } else {
                let selected = try #require(buttons["component-review-" + action])
                #expect(selected.accessibilityPerformPress?() == true)
            }
            try await settle()
            #expect(approval.review == nil && probe.actions == 0)
            if action == "cancel" || action == "escape" {
                #expect(window.attachedSheet == nil && probe.dismissed == 1)
                #expect(host.status == "waiting" && host.decisions.isEmpty)
                // The same request is still pending. Opening it again must
                // inspect it anew, never vote using the previous review.
                host.proof = String(repeating: "c", count: 64)
                let reopened = HomeComponentApproval(workspace: host.workspace, item: host.item, client: host.makeClient())
                let second = Probe()
                let returned = try await show(second) { _, _ in HomeComponentReview(approval: reopened) }
                defer { returned.close() }
                await approval.decide(allow: false)
                #expect(reopened.review?.digest == host.proof)
                #expect(host.actions == ["catalog", "approve", "catalog", "approve"])
                try await click(returned)
                #expect(returned.attachedSheet == nil && second.dismissed == 1)
                #expect(host.status == "waiting" && host.decisions.isEmpty)
            } else {
                #expect(host.decisions.count == 1 && host.status == (action == "allow" ? "ok" : "denied"))
                #expect(approval.result == (action == "allow" ? L10n.text("Completed") : L10n.text("Denied")))
                try capture(try #require(window.attachedSheet), "home-result-" + action)
            }
        }
    }

    @Test func componentReadersAndCopyChoiceReturnWithoutSavingOrOpening() async throws {
        let token = ComponentJSON.string(String(repeating: "0", count: 64))
        let source = ComponentJSON.object(["name": .string("Demo.csv"), "size": .number(90),
            "kind": .string("external"), "handle": token, "digest": token, "transfer": token])
        let copy = try ComponentFileCopy(source, selected: source, epoch: UUID(), host: UUID(), device: UUID())
        let preview = try ComponentFilePreview(.object(["name": .string("Demo.csv"), "size": .number(90),
            "kind": .string("external"), "preview": .object(["type": .string("table"),
                "rows": .array([.array([.string("SKU")]), .array([.string("001")])])])]),
            action: "preview", epoch: UUID())
        var output = ComponentJSON.object(["contentPreview": .object(["version": .number(1),
            "untrusted": .bool(true), "source": .string("example.test"), "blocked": .bool(true),
            "blocks": .array([.object(["text": .string("Synthetic content")])])])])
        let content = try ComponentContentPreview(output: &output, epoch: UUID())
        for index in 0..<3 {
            let probe = Probe()
            let window = try await show(probe) { _, _ in
                switch index {
                case 0:
                    ComponentContentSheet(item: content, label: "Demo") { true }.managementSheetSize()
                case 1:
                    ComponentFilePreviewSheet(item: preview, host: "Host", active: true, server: nil)
                        .managementSheetSize()
                default:
                    ComponentFileCopySheet(item: copy, source: "Host", receiver: "Reader", server: nil) { [] }
                }
            }
            defer { window.close() }
            try capture(try #require(window.attachedSheet), ["content", "file-preview", "file-copy"][index])
            try await click(window)
            #expect(probe.dismissed == 1 && probe.actions == 0 && window.attachedSheet == nil)
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @Test func addressHandoffProtectsTypedTextAndNeverSends() async throws {
        let fixture = ContactDeliveryTests.Fixture()
        try await fixture.setup()
        let delivery = try fixture.delivery()
        let workspace = Workspace(preview: true)
        let probe = Probe()
        let window = try await show(probe) { _, _ in
            ContactDeliverySheet(workspace: workspace, delivery: delivery, title: "Draft", destination: "Test")
        }
        defer { window.close() }
        let sheet = try #require(window.attachedSheet)
        let body = try #require(sheet.contentView)
        let field = try #require(descendants(body).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        try #require(sheet.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let value = "测试 Draft"
        editor.insertText(value, replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        for keep in [true, false] {
            try await click(window)
            let alert = try #require(sheet.attachedSheet)
            if keep { try capture(alert, "address-discard") }
            try await click(window)
            #expect(sheet.attachedSheet === alert && window.attachedSheet === sheet)
            #expect(probe.dismissed == 0 && probe.actions == 0)
            let view = try #require(alert.contentView)
            let label = keep ? L10n.text("Keep editing") : L10n.text("Discard changes")
            let button = try #require(descendants(view).compactMap { $0 as? NSButton }.first { $0.title == label })
            button.performClick(nil)
            try await settle()
            if keep {
                try capture(sheet, "address-kept")
                #expect(sheet.attachedSheet == nil && probe.presented)
                #expect(field.stringValue == value || editor.string == value)
            }
        }
        #expect(probe.dismissed == 1 && probe.actions == 0)
        #expect(!fixture.calls.contains { ["invoke", "approve"].contains($0.text("action")) })
    }
}
#endif
