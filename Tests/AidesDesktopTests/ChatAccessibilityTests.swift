#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct ChatAccessibilityTests {
    /// AX is queried only in our own invisible preview window. No system setting changes.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TEST_CHAT_AX"] == "1"))
    func drawingLabelsAndZoomFollowTheSelectedLanguage() async throws {
        let sample = #"""
        {"width":320,"height":160,"duration":4,"background":"#ffffff","nodes":[
          {"shape":"text","text":"Amplitude · 42","size":13,"x":12,"y":20},
          {"shape":"circle","r":7,"fill":"#ff0000","frames":[{"t":0,"x":10,"y":20},{"t":1,"x":120,"y":20}]}
        ]}
        """#
        let drawing = try JSONDecoder().decode(ComponentJSON.self, from: Data(sample.utf8))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for chinese in [false, true] {
            let controller = CanvasDrawingController()
            controller.load(drawing)
            controller.seek(0.375)
            let locale = Locale(identifier: chinese ? "zh-Hans" : "en")
            let view = CanvasDrawingView(drawing: drawing, paused: true, controller: controller) { _, _ in
                Issue.record("Camera gestures must remain local")
            }
            .environment(\.desktopTypography, DesktopTypography(ui: 20))
            .environment(\.locale, locale)
            .environment(\.colorScheme, chinese ? .dark : .light)
            .frame(width: 260)
            .padding(10)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            defer { window.close() }
            window.orderBack(nil)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            let graphic = chinese ? "二维绘图" : "2D drawing"
            let timeline = chinese ? "动画时间轴" : "Animation timeline"
            var descriptions = [String: String]()
            var hint: String?
            var zoomed = false
            repeat {
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                var pending: [AnyObject] = [host]
                var seen = Set<ObjectIdentifier>()
                while let item = pending.popLast(), seen.count < 200 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    if let label = item.accessibilityLabel?() ?? item.accessibilityTitle?() {
                        if label == timeline || label == graphic {
                            descriptions[label] = item.accessibilityValueDescription?()
                            if label == graphic { hint = item.accessibilityHelp?() }
                        }
                        if label == (chinese ? "放大" : "Zoom in"), !zoomed {
                            zoomed = item.accessibilityPerformPress?() == true
                        }
                    }
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
            } while !zoomed && ContinuousClock.now < deadline
            #expect(descriptions[graphic] == "Amplitude · 42")
            #expect(descriptions[timeline] == (chinese ? "1.5 秒" : "1.5 seconds"))
            #expect(hint == (chinese ? "放大后拖动或按方向键平移。" : "Zoom in, then drag or use the arrow keys to pan."))
            #expect(zoomed)
            #expect(controller.viewport.zoom > 1)
            #expect(controller.viewport.fraction == 0.375)
        }
    }
}
#endif
