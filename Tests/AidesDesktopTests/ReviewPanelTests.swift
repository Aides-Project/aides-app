#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ReviewPanelTests {
    @Test func submitOnlyOnceUntilAnotherPresentation() {
        var first = ReviewSubmission()
        let initial = first.begin()
        let repeated = first.begin()
        #expect(initial && !repeated && first.submitted)
        var another = ReviewSubmission()
        let next = another.begin()
        let stale = first.begin()
        #expect(next && !stale)
    }

    @Test func cancelDisclosesWhetherTheRequestRemainsPending() {
        let deny = ReviewCancelEffect.deny.notice.key
        let close = ReviewCancelEffect.leavePending.notice.key
        #expect(deny.contains("declines"))
        #expect(close.contains("pending"))
        #expect(L10n.lookup(deny, language: .simplifiedChinese).contains("拒绝"))
        #expect(L10n.lookup(close, language: .simplifiedChinese).contains("等待审批"))
    }

    @Test func reviewMetadataContrastsWithEitherSurface() {
        for dark in [false, true] {
            for increased in [false, true] {
                let palette = DesktopPalette(accent: .init(0.2, 0.4, 0.8), dark: dark, increased: increased)
                let ink = ReviewSecondary.ink(palette)
                #expect(ink.contrast(with: palette.surface) >= (increased ? 8 : 6.5))
            }
        }
    }

    @Test func smallerParentAndLargerDisplayDoNotForceWideSheets() {
        let sizes: [CGSize] = [.init(width: 320, height: 300), .init(width: 550, height: 498),
                               .init(width: 1160, height: 780)]
        let ideal = CGSize(width: 640, height: 570)
        for available in sizes {
            let size = ReviewPanel.size(available: available, preferred: ideal)
            #expect(size.width == min(available.width, ideal.width))
            #expect(size.height == min(available.height, ideal.height))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_REVIEW_PREVIEWS"] != nil))
    func repeatedPressAndEscapeInNarrowAndWideNativeReviews() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_REVIEW_PREVIEWS"])
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "reviews.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: defaults)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(locale) {
            for width in [320, 550, 570, 571, 650, 796, 1160] {
                for dark in [false, true] {
                    locale.language = dark ? .simplifiedChinese : .english
                    let height = width == 320 ? 300 : width == 1160 ? 780 : 498
                    let type = DesktopTypography(ui: dark || width == 320 ? 20 : 13, code: dark ? 26 : 10, content: dark ? 28 : 11)
                    let outcome: ReviewCancelEffect = dark ? .leavePending : .deny
                    var decisions: [Bool?] = []
                    let root = ComponentApprovalSheet(source: String(repeating: "Source ", count: 12),
                        summary: String(repeating: "Review · 操作\n", count: 80), detail: nil,
                        devices: ["A → B", "C"], cancelEffect: outcome) { decisions.append($0) }
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.desktopTypography, type)
                        .environment(\.colorScheme, dark ? .dark : .light)
                    let view = NSHostingView(rootView: root)
                    view.sizingOptions = []
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    window.contentView = view
                    window.alphaValue = 0
                    window.ignoresMouseEvents = true
                    window.orderBack(nil)
                    defer { window.close() }
                    try await Task.sleep(for: .milliseconds(150))
                    view.layoutSubtreeIfNeeded()
                    #expect(decisions.isEmpty)
                    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    try data.write(to: folder.appending(path: "component-review-\(width)-\(dark ? "zh" : "en").png"))
                    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                    _ = view.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 10, y: 10)))
                    var pending: [AnyObject] = [view]
                    var seen = Set<ObjectIdentifier>()
                    var buttons: [String: AnyObject] = [:]
                    while let node = pending.popLast(), seen.count < 500 {
                        guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                        if let id = node.accessibilityIdentifier?(), id.hasPrefix("component-review-"),
                           let frame = node.accessibilityFrame?(), !frame.isEmpty {
                            let local = window.convertFromScreen(frame)
                            if window.contentLayoutRect.contains(local) { buttons[id] = node }
                        }
                        pending += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                    }
                    let approve = try #require(buttons["component-review-allow"])
                    let deny = try #require(buttons["component-review-deny"])
                    _ = try #require(buttons["component-review-cancel"])
                    let expected: Bool?
                    if width == 320 {
                        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
                        window.sendEvent(escape)
                        expected = nil
                    } else {
                        #expect((dark ? deny : approve).accessibilityPerformPress?() == true)
                        expected = !dark
                    }
                    _ = approve.accessibilityPerformPress?()
                    _ = deny.accessibilityPerformPress?()
                    try await Task.sleep(for: .milliseconds(100))
                    #expect(decisions == [expected])
                }
            }
        }
    }
}
#endif
