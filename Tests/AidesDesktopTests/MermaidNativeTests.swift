#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct MermaidNativeTests {
    /// Only our own invisible host. The export guard denies both transfer
    /// paths before a system pasteboard or file picker can be touched.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MERMAID_PREVIEWS"] != nil))
    func diagramToggleZoomAndRevokedExport() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_MERMAID_PREVIEWS"])
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "test.mermaid." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let locale = DesktopLocalization(preferences: prefs)
        try await DesktopLocalization.$shared.withValue(locale) {
            for chinese in [false, true] {
                locale.language = chinese ? .simplifiedChinese : .english
                var denied = 0
                let root = ChatMermaidView(source: MermaidDiagramTests.flow, canExport: { denied += 1; return false })
                    .padding(12).frame(width: chinese ? 310 : 560, height: 470)
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.locale, L10n.locale)
                    .environment(\.desktopTypography, DesktopTypography(ui: chinese ? 19 : 14, content: 21))
                    .environment(\.colorScheme, chinese ? .dark : .light)
                let host = NSHostingView(rootView: root)
                let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: chinese ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer { window.close() }
                window.orderBack(nil)

                @MainActor func press(_ target: String) async throws {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    var labels: [String] = []
                    repeat {
                        try await Task.sleep(for: .milliseconds(100))
                        host.layoutSubtreeIfNeeded()
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var pending: [AnyObject] = [host]
                        var seen = Set<ObjectIdentifier>()
                        labels = []
                        while let item = pending.popLast(), seen.count < 250 {
                            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                            if let label = item.accessibilityLabel?() ?? item.accessibilityTitle?() {
                                labels.append(label)
                                if label == target, item.accessibilityPerformPress?() == true { return }
                            }
                            pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                    } while ContinuousClock.now < deadline
                    Issue.record("Missing \(target) in synthetic preview \(labels)")
                    throw CancellationError()
                }
                @MainActor func capture(_ name: String) async throws -> Data {
                    try await Task.sleep(for: .milliseconds(150))
                    host.layoutSubtreeIfNeeded()
                    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let png = try #require(rep.representation(using: .png, properties: [:]))
                    let file = name + (chinese ? "-narrow-zh.png" : "-en.png")
                    try png.write(to: URL(fileURLWithPath: path).appending(path: file), options: .withoutOverwriting)
                    return png
                }
                try await press(chinese ? "适应窗口" : "Fit diagram")
                let original = try await capture("inline")
                try await press(chinese ? "放大" : "Zoom in")
                let zoomed = try await capture("zoomed")
                #expect(original != zoomed)
                try await press(chinese ? "查看源码" : "Show source")
                let code = try await capture("source")
                #expect(zoomed != code)
                try await press(chinese ? "查看图解" : "Show diagram")
                try await press(chinese ? "复制 Mermaid 源码" : "Copy Mermaid source")
                try await press(chinese ? "导出 PNG 图像" : "Export diagram as PNG")
                #expect(denied == 2)
            }
        }
    }
}
#endif
