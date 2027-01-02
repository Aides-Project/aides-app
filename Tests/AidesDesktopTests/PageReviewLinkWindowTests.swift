#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The page recreation here deliberately has no original form or Home item.
/// Use the production link and sheet, including their dismissal callbacks.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_PAGE_REVIEW_EVIDENCE"] != nil))
struct PageReviewLinkWindowTests {
    private final class Page: ObservableObject {
        @Published var client: ComponentClient?
        @Published var blocked = true
        @Published var notices: [String] = []
        var choices: [Bool] = []
    }

    private struct Surface: View {
        @ObservedObject var page: Page
        let workspace: Workspace
        let binding: ComponentJSON

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                if let client = page.client {
                    Text(verbatim: binding.fieldName).desktopUIFont(.headline)
                    if let ticket = workspace.pageReviews.ticket(for: binding, planner: false, in: workspace, client: client) {
                        PageReviewLink(workspace: workspace, client: client, ticket: ticket) { _, allow in
                            page.choices.append(allow)
                            return false
                        } report: { page.notices.append($0) }
                        .id(ticket.id)
                        .disabled(page.blocked)
                    } else if let notice = page.notices.last {
                        Text(verbatim: notice).accessibilityIdentifier("page-review-outcome")
                    }
                }
            }
            .padding(24)
            .frame(width: 820, height: 700, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    @Test func dismissReturnAndDecideInTheOriginalScope() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["AIDES_PAGE_REVIEW_EVIDENCE"])
        try #require(path.hasPrefix("/") && path == env["AIDES_LANGUAGE_WINDOWS"])
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let domain = try #require(DesktopLocalization.isolatedWindowDomain)
        let defaults = try #require(DesktopLocalization.isolatedWindowPreferences)
        defer { defaults.removePersistentDomain(forName: domain) }
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                        kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for language in [AppLanguage.english, .simplifiedChinese] {
            DesktopLocalization.shared.language = language
            try await exercise(language, directory: directory, revoke: false)
        }
        try await exercise(.simplifiedChinese, directory: directory, revoke: true)
    }

    private func exercise(_ language: AppLanguage, directory: URL, revoke: Bool) async throws {
        let allow = language == .simplifiedChinese
        let host = PageApprovalFixture(project: allow ? UUID() : nil)
        host.origin = host.reviewer.id
        _ = try host.open()
        host.publish([])
        await host.client.refresh()
        let marks = host.workspace.pageReviews
        let pending = host.inspection.updating("approval", .string(host.key.uuidString))
        marks.hold(pending, source: host.binding, target: host.binding, planner: false, in: host.workspace, client: host.client)
        let page = Page()
        page.client = host.client
        let content = Surface(page: page, workspace: host.workspace, binding: host.binding)
            .environment(\.locale, language.locale)
            .environment(\.layoutDirection, language.layoutDirection)
            .environment(\.desktopTypography, DesktopTypography(ui: allow ? 20 : 13))
            .environment(\.colorScheme, allow ? .dark : .light)
        let window = NSWindow(contentRect: NSRect(x: 8, y: 8, width: 820, height: 700),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: allow ? .darkAqua : .aqua)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = NSHostingView(rootView: content)
        window.orderBack(nil)
        let prefix = language.rawValue + "-"
        try await wait { control("open-page-approval", in: window)?.isAccessibilityEnabled?() == false }
        #expect(host.actions == ["catalog"] && host.workspace.home.snapshot?.items == [])
        page.blocked = false
        let sheet = try await open(window)
        if revoke {
            let original = try #require(control("component-review-allow", in: sheet))
            host.hidden = true
            await host.client.refresh(force: true)
            try await wait { window.attachedSheet == nil && control("open-page-approval", in: window) == nil }
            _ = original.accessibilityPerformPress?()
            try await Task.sleep(for: .milliseconds(120))
            #expect(host.status == "waiting" && host.decisions.isEmpty && page.choices.isEmpty)
            #expect(host.actions == ["catalog", "approve", "catalog"])
            return
        }
        try capture(sheet, directory.appending(path: prefix + "review.png"))
        if allow {
            let close = try #require(control("component-review-cancel", in: sheet))
            #expect(close.accessibilityPerformPress?() == true)
        } else {
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            sheet.sendEvent(escape)
        }
        try await wait { window.attachedSheet == nil && control("open-page-approval", in: window) != nil }
        try capture(window, directory.appending(path: prefix + "after-close.png"))
        #expect(host.actions == ["catalog", "approve"] && host.status == "waiting")
        #expect(page.notices.isEmpty && page.choices.isEmpty && host.decisions.isEmpty)

        page.client = nil
        try await wait { control("open-page-approval", in: window) == nil }
        host.client.invalidate()
        let next = host.makeClient()
        await next.refresh()
        host.proof = String(repeating: "c", count: 64)
        page.client = next
        let returned = try await open(window)
        #expect(host.actions == ["catalog", "approve", "catalog", "approve"] && host.decisions.isEmpty)
        let chosen = try #require(control(allow ? "component-review-allow" : "component-review-deny", in: returned))
        let opposite = try #require(control(allow ? "component-review-deny" : "component-review-allow", in: returned))
        try #require(chosen.accessibilityPerformPress?() == true)
        _ = chosen.accessibilityPerformPress?()
        _ = opposite.accessibilityPerformPress?()
        let expected = allow ? L10n.text("Completed") : L10n.text("Denied")
        try await wait {
            guard window.attachedSheet == nil, let notice = control("page-review-outcome", in: window) else { return false }
            if notice.accessibilityLabel?() == expected { return true }
            if let text: String = notice.accessibilityValue?() { return text == expected }
            return false
        }
        try capture(window, directory.appending(path: prefix + "outcome.png"))
        #expect(control("open-page-approval", in: window) == nil)
        #expect(page.notices == [expected] && page.choices == [allow])
        #expect(host.status == (allow ? "ok" : "denied") && host.decisions.count == 1)
        #expect(host.decisions.first?["reviewDigest"] == .string(host.proof))
        #expect(host.actions == ["catalog", "approve", "catalog", "approve", "approve"])
    }

    private func open(_ window: NSWindow) async throws -> NSWindow {
        try await wait { control("open-page-approval", in: window)?.isAccessibilityEnabled?() == true }
        let button = try #require(control("open-page-approval", in: window))
        try #require(button.accessibilityPerformPress?() == true)
        try await wait {
            guard let sheet = window.attachedSheet else { return false }
            return ["cancel", "allow", "deny"].allSatisfy {
                control("component-review-" + $0, in: sheet)?.isAccessibilityEnabled?() == true
            }
        }
        return try #require(window.attachedSheet)
    }

    private func control(_ id: String, in window: NSWindow) -> AnyObject? {
        guard let body = window.contentView else { return nil }
        body.layoutSubtreeIfNeeded()
        var owned: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &owned)
        _ = body.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var nodes: [AnyObject] = [body]
        var seen = Set<ObjectIdentifier>()
        while let node = nodes.popLast(), seen.count < 600 {
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if node.accessibilityIdentifier?() == id, let frame = node.accessibilityFrame?(), !frame.isEmpty,
               window.contentLayoutRect.contains(window.convertFromScreen(frame)) { return node }
            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        return nil
    }

    private func wait(at location: Testing.SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(50))
            if ready() { return }
        }
        try #require(ready(), sourceLocation: location)
    }

    private func capture(_ window: NSWindow, _ file: URL) throws {
        let body = try #require(window.contentView)
        body.layoutSubtreeIfNeeded()
        let pixels = try #require(body.bitmapImageRepForCachingDisplay(in: body.bounds))
        body.cacheDisplay(in: body.bounds, to: pixels)
        let png = try #require(pixels.representation(using: .png, properties: [:]))
        try png.write(to: file, options: .withoutOverwriting)
    }
}
#endif
