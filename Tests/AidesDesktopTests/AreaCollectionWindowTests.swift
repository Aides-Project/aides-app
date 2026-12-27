#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct AreaCollectionWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_COLLECTION_EVIDENCE"] != nil))
    func existingCollectionThenFocusedCreateAndCancel() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_COLLECTION_EVIDENCE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "aides.tests.collections." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: preferences)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        try await DesktopLocalization.$shared.withValue(language) {
            for theme in DesktopTheme.allCases {
                for narrow in [false, true] {
                    // AppKit can lay out individual rows after leaving the
                    // Swift Testing task. Match its process-local fallback to
                    // this window without touching the user's saved language.
                    let target: AppLanguage = narrow ? .simplifiedChinese : .english
                    let process = UserDefaults.standard
                    let domain = UserDefaults.argumentDomain
                    let original = process.volatileDomain(forName: domain)
                    var arguments = original
                    arguments["aides.language"] = target.rawValue
                    process.setVolatileDomain(arguments, forName: domain)
                    defer { process.setVolatileDomain(original, forName: domain) }
                    language.language = target
                    let fallback = await Task.detached { DesktopLocalization.shared.language }.value
                    try #require(fallback == target && language.language == target)
                    let workspace = Workspace(preview: true)
                    let area = Area(name: "Design", icon: .book, sortOrder: 0)
                    workspace.state.areas = [area]
                    let name = narrow ? "日历" : "Calendar"
                    let manager = ComponentJSON.object(["id": .string("manager"),
                        "manifest": .object(["name": .string(name), "icon": .string("calendar")])])
                    let dataset = ComponentJSON.object(["id": .string("sample"), "area": .string(area.id.uuidString),
                        "name": .string(name), "manager": .string("manager"), "recordCount": .number(7)])
                    let client = ComponentClient(area: area.id) { request in
                        #expect(request["action"] == .string("catalog"))
                        return .object(["revision": .number(1), "installations": .array([manager]),
                                        "copies": .array([]), "datasets": .array([dataset])])
                    }
                    await client.refresh()
                    let root = ComponentDataSettings(workspace: workspace, client: client, revision: 1,
                        confirmation: .constant(nil), error: .constant(nil))
                        .frame(width: narrow ? 335 : 820, height: 560)
                        .background(theme.palette(dark: narrow).surface.color)
                        .environment(\.desktopTypography, DesktopTypography(ui: narrow ? 20 : 13))
                        .environment(\.desktopAccent, DesktopAccent(theme: theme))
                        .environment(\.colorScheme, narrow ? .dark : .light)
                        .environment(\.locale, L10n.locale)
                        .defaultAppStorage(preferences)
                    let host = NSHostingView(rootView: root)
                    let panel = NSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                    panel.isReleasedWhenClosed = false
                    panel.alphaValue = 0
                    panel.ignoresMouseEvents = true
                    defer { panel.close() }
                    panel.contentView = host
                    panel.appearance = NSAppearance(named: narrow ? .darkAqua : .aqua)
                    panel.orderBack(nil)

                    @MainActor func settle() async throws {
                        try await Task.sleep(for: .milliseconds(180))
                        host.layoutSubtreeIfNeeded()
                    }
                    @MainActor func field(in view: NSView) -> NSTextField? {
                        if let input = view as? NSTextField, input.isEditable { return input }
                        for child in view.subviews {
                            if let input = field(in: child) { return input }
                        }
                        return nil
                    }
                    @MainActor func elements() -> [AnyObject] {
                        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                        _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
                        var seen = Set<ObjectIdentifier>()
                        var nodes: [AnyObject] = [host]
                        var result: [AnyObject] = []
                        while let node = nodes.popLast(), seen.count < 500 {
                            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                            result.append(node)
                            nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                        }
                        return result
                    }
                    @MainActor func control(_ id: String) async throws -> AnyObject {
                        let end = ContinuousClock.now + .seconds(3)
                        repeat {
                            try await settle()
                            if let node = elements().first(where: { $0.accessibilityIdentifier?() == id }) { return node }
                        } while ContinuousClock.now < end
                        Issue.record("Missing collection control \(id)")
                        throw ServerError.invalidResponse
                    }
                    @MainActor func checkLanguage(creating: Bool) {
                        var text = [String]()
                        for node in elements() {
                            if let title = node.accessibilityTitle?() { text.append(title) }
                            if let label = node.accessibilityLabel?() { text.append(label) }
                            // Disclosure groups expose a Boolean value. Only
                            // read AXValue as text for static text nodes.
                            if node.accessibilityRole?() == .staticText, let value: String = node.accessibilityValue?() {
                                text.append(value)
                            }
                        }
                        let common = [("7 records", "7 条记录"), ("Manage collection", "管理集合"), ("View", "查看")]
                        let step = creating ? [("Collection name", "资料集合名称"), ("Cancel", "取消"), ("Create", "创建")]
                            : [("Collections", "集合"), ("New collection", "新建集合")]
                        for (english, chinese) in common + step {
                            let expected = narrow ? chinese : english
                            let unexpected = narrow ? english : chinese
                            #expect(text.contains(expected))
                            #expect(!text.contains(unexpected))
                        }
                    }
                    @MainActor func capture(_ stage: String) throws {
                        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: image)
                        let data = try #require(image.representation(using: .png, properties: [:]))
                        let file = "\(theme.rawValue)-\(language.language.rawValue)-\(stage).png"
                        try data.write(to: folder.appending(path: file))
                    }
                    let start = try await control("area-collection-new")
                    #expect(field(in: host) == nil)
                    _ = try await control("area-data-open-sample")
                    try capture("list")
                    checkLanguage(creating: false)
                    try #require(start.accessibilityPerformPress?() == true)
                    _ = try await control("area-collection-create")
                    let editor = try #require(field(in: host)?.currentEditor() as? NSTextView)
                    #expect(panel.firstResponder === editor)
                    let input = narrow ? "新资料" : "Research"
                    editor.insertText(input, replacementRange: editor.selectedRange())
                    let cancel = try await control("area-collection-cancel")
                    #expect(field(in: host)?.stringValue == input)
                    try capture("create")
                    checkLanguage(creating: true)
                    try #require(cancel.accessibilityPerformPress?() == true)
                    _ = try await control("area-collection-new")
                    #expect(field(in: host) == nil)
                    #expect(client.datasets == [dataset])
                }
            }
        }
    }
}
#endif
