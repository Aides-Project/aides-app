#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor struct ComponentApprovalLayoutTests {
    @Test func largeTextReviewFitsNarrowWindowAndScrollsOnlyItsDetails() throws {
        let suite = "review-layout-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        try DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                let sheet = ComponentApprovalSheet(source: "Example", summary: String(repeating: "Example\n", count: 120),
                    detail: nil, devices: ["Laptop → Studio"]) { _ in Issue.record("Unexpected decision") }
                    .environment(\.desktopTypography, DesktopTypography(ui: 20))
                let view = NSHostingView(rootView: sheet)
                view.sizingOptions = []
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 400),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                let scroll = try #require(details(in: view))
                let bounds = scroll.convert(scroll.bounds, to: view)
                #expect(view.bounds.width == 360)
                #expect(view.bounds.insetBy(dx: 16, dy: 40).contains(bounds))
                #expect(try #require(scroll.documentView).bounds.height > bounds.height)
            }
        }
    }

    private func details(in parent: NSView) -> NSScrollView? {
        if let scroll = parent as? NSScrollView { return scroll }
        return parent.subviews.lazy.compactMap { self.details(in: $0) }.first
    }
}
#endif
