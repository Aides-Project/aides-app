#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct MermaidNativeTests {
    @Test func copyChecksLiveAccessBeforeTouchingPasteboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(board.setString("keep", forType: .string))
        let before = board.changeCount
        var allowed = true
        let source = MermaidDiagramTests.reading
        let command = { ChatMermaidView.copy(source, to: board) { allowed } }
        allowed = false
        #expect(!command())
        #expect(board.changeCount == before)
        #expect(board.string(forType: .string) == "keep")
        allowed = true
        #expect(command())
        #expect(board.string(forType: .string) == source)
    }

    @Test func expandedDiagramFitsAvailableWidth() {
        let widths = ChatReadingWidths(row: 286, viewport: 430)
        #expect(widths.content(expanded: true, fit: true) == widths.container(expanded: true))
    }

    /// Invisible host using synthetic inputs. No accessibility access to
    /// other applications, writes to the general pasteboard or save sheets.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MERMAID_PREVIEWS"] != nil))
    func diagramActionsAndRevokedExport() async throws {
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
                @MainActor func root(_ source: String, expanded: Bool = false, fenced: Bool = false,
                                     theme: DesktopTheme = .sunlitIsle) -> some View {
                    ChatMermaidView(source: source, expanded: expanded, offersSourceCopy: !fenced,
                                    canExport: { denied += 1; return false })
                        .padding(12).frame(width: chinese ? 310 : 560, height: expanded ? 690 : 480)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.locale, L10n.locale)
                        .environment(\.desktopTypography, DesktopTypography(ui: chinese ? 19 : 14, content: chinese ? 21 : 16))
                        .environment(\.desktopAccent, DesktopAccent(theme: theme))
                        .environment(\.colorScheme, chinese ? .dark : .light)
                }
                let host = NSHostingView(rootView: root(MermaidDiagramTests.flow))
                let window = NSWindow(contentRect: .init(origin: .zero, size: host.fittingSize),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: chinese ? .darkAqua : .aqua)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                defer { window.close() }
                window.orderBack(nil)

                @MainActor func elements() -> [AnyObject] {
                    host.layoutSubtreeIfNeeded()
                    _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                    _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
                    var pending: [AnyObject] = [host]
                    var seen = Set<ObjectIdentifier>()
                    var result: [AnyObject] = []
                    while let item = pending.popLast(), seen.count < 250 {
                        guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                        result.append(item)
                        pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                    }
                    return result
                }
                @MainActor func title(_ item: AnyObject) -> String {
                    if let label = item.accessibilityLabel?(), !label.isEmpty { return label }
                    if let label = item.accessibilityTitle?(), !label.isEmpty { return label }
                    return (item as? NSAccessibilityProtocol)?.accessibilityValue() as? String ?? ""
                }
                @MainActor func find(_ target: String) async throws -> AnyObject {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                    repeat {
                        try await Task.sleep(for: .milliseconds(100))
                        if let item = elements().first(where: { title($0).contains(target) }) { return item }
                    } while ContinuousClock.now < deadline
                    Issue.record("Missing \(target) in synthetic preview \(elements().map { title($0) })")
                    throw CancellationError()
                }
                @MainActor func press(_ target: String) async throws {
                    let item = try await find(target)
                    #expect(item.accessibilityPerformPress?() == true)
                }
                @MainActor func capture(_ name: String) async throws -> Data {
                    try await Task.sleep(for: .milliseconds(150))
                    let forbidden = ["查看源码", "Show source", "复制 Mermaid 源码", "Copy Mermaid source",
                                     "复制源码", "Copy source", "Mermaid 源码", "Mermaid source"]
                    for item in elements() {
                        #expect(!forbidden.contains(title(item)))
                    }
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
                try await press(chinese ? "适应窗口" : "Fit diagram")
                let restored = try await capture("fit")
                #expect(restored != zoomed)
                try await press(chinese ? "导出 PNG…" : "Export PNG…")
                #expect(denied == 1)
                #expect(window.attachedSheet == nil)

                let copy = chinese ? "复制源码" : "Copy source"
                @MainActor func copyActions() -> [NSAccessibilityCustomAction] {
                    elements().flatMap { $0.accessibilityCustomActions?() ?? [] }.filter { $0.name == copy }
                }
                let command = try #require(copyActions().first)
                let change = NSPasteboard.general.changeCount
                if let perform = command.handler {
                    _ = perform()
                } else if let action = command.selector, let target = command.target {
                    _ = target.perform(action, with: command)
                } else { Issue.record("Missing custom copy action") }
                try await Task.sleep(for: .milliseconds(100))
                #expect(denied == 2)
                #expect(NSPasteboard.general.changeCount == change)

                host.rootView = root(MermaidDiagramTests.reading)
                _ = try await find("计算日均")
                _ = try await capture("reading")
                for theme in DesktopTheme.allCases where theme != .sunlitIsle {
                    host.rootView = root(MermaidDiagramTests.reading, theme: theme)
                    _ = try await capture("reading-" + theme.rawValue)
                }
                host.rootView = root(MermaidDiagramTests.sequence, expanded: true)
                window.setContentSize(host.fittingSize)
                _ = try await find("发起人")
                _ = try await capture("expanded")
                host.rootView = root("flowchart LR\nA[<script>]")
                window.setContentSize(host.fittingSize)
                _ = try await find(chinese ? "第 2 行" : "Line 2")
                _ = try await capture("failure")
                host.rootView = root(MermaidDiagramTests.architecture, fenced: true)
                _ = try await find("Database")
                _ = try await capture("fenced")
                #expect(copyActions().isEmpty)
            }
        }
    }
}
#endif
