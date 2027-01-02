import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct WidgetGalleryViewTests {
    @Test func previewsKeepGridProportionsAndWrapBetweenWholeCards() {
        for width in [300, 383, 384, 580, 584, 783, 784, 813, 814, 826, 859, 1160] {
            for scale in [1.0, 2.0] {
                for font in [13, 15, 20] {
                    let metrics = WidgetGalleryMetrics(width: CGFloat(width), scale: scale, font: CGFloat(font))
                    let grid = metrics.geometry
                    let rows = metrics.rows(WidgetGridSize.allCases)
                    #expect(rows.flatMap { $0 } == [.small, .medium, .large])
                    #expect(grid.cell >= (font > 15 ? 184 : 150))
                    #expect(grid.size(for: .medium).width == 2 * grid.cell + grid.gap)
                    #expect(grid.size(for: .large).height == grid.size(for: .medium).width)
                    #expect(grid.size(for: .medium).height == grid.cell)
                    #expect(grid.cell * scale == (grid.cell * scale).rounded())
                    for row in rows {
                        let used = row.reduce(CGFloat.zero) { $0 + grid.size(for: $1).width + grid.gap }
                        #expect(used - grid.gap <= metrics.width)
                    }
                    if width == 826 { #expect(rows.count == (font > 15 ? 2 : 1)) }
                    if width < 384 { #expect(metrics.width == 384 && rows.count == 3) }
                }
            }
        }
    }

    @Test func onlyDecisionsCanTriggerActions() {
        let interactive: [WidgetGalleryCard.Kind] = [.add, .choose, .configure]
        let feedback: [WidgetGalleryCard.Kind] = [.added, .pending, .unavailable, .preview]
        #expect(interactive.allSatisfy { $0.interactive })
        #expect(feedback.allSatisfy { !$0.interactive })
        #expect((interactive + feedback).filter { $0.glyph == "plus" } == [.add])
        #expect(WidgetGalleryCard.Kind.choose.glyph == "list.bullet")
        for language in AppLanguage.allCases {
            let labels = WidgetGridSize.allCases.map { WidgetGalleryCard.specification($0, language: language) }
            let sizes = ["1 × 1", "2 × 1", "2 × 2"]
            for (label, size) in zip(labels, sizes) {
                let suffix = language.layoutDirection == .rightToLeft ? "\u{2066}\(size)\u{2069}" : size
                #expect(label.hasSuffix(suffix))
            }
        }
    }

    @Test func narrowWindowsSpendOnlyPreviewMarginsBeforeScrolling() {
        for (viewport, inset) in [(375, 3), (389, 3), (390, 3), (400, 8), (416, 16), (570, 16)] {
            let metrics = WidgetGalleryMetrics(width: CGFloat(viewport), scale: 2, font: 20, inset: 16)
            #expect(metrics.inset == CGFloat(inset))
            #expect(metrics.scrollsHorizontally == (viewport < 390))
            #expect(metrics.geometry.size(for: .large).width == 384)
            #expect(metrics.rows(WidgetGridSize.allCases) == [[.small], [.medium], [.large]])
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_WIDGET_GALLERY"] == "1"))
    func nativeFaceAndBadgeKeyboardActivateOneButtonEach() async throws {
        _ = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()),
                                         kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let sample = WidgetGallerySample(generation: "1", title: "Calendar", size: .small,
                                         component: "calendar", entry: "agenda", template: nil,
                                         preferences: ["en"], tables: [:])
        var actions = 0
        let card = WidgetGalleryCard(sample: sample, geometry: WidgetGridGeometry(width: 384),
                                     target: "Coding", kind: .add, status: "Add", identifier: "gallery-test") {
            actions += 1
        }
        .environment(\.appearsActive, true)
        .frame(width: 184, height: 280, alignment: .topLeading)
        let host = GalleryInputHost(rootView: card)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 184, height: 280), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let first = try #require(host.nextValidKeyView)
        try #require(window.makeFirstResponder(first))
        try await Task.sleep(for: .milliseconds(150))
        for (character, code) in [(" ", UInt16(49)), ("\r", UInt16(36))] {
            let before = actions
            for eventType in [NSEvent.EventType.keyDown, .keyUp] {
                let key = try #require(NSEvent.keyEvent(with: eventType, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: code))
                window.sendEvent(key)
            }
            try await Task.sleep(for: .milliseconds(90))
            #expect(actions == before + 1)
        }
        for point in [CGPoint(x: 161, y: 257), CGPoint(x: 92, y: 188), CGPoint(x: 16, y: 117)] {
            let before = actions
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(90))
            #expect(actions == before + 1)
        }
    }
}

private final class GalleryInputHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
