#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
@Suite(.serialized)
struct RuleSettingsWindowTests {
    private final class Panel: NSPanel {
        override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) {
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            super.addChildWindow(child, ordered: place)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_RULE_CAPTURE"] != nil),
          arguments: [AppLanguage.english, .simplifiedChinese])
    func editingAndApplyingTheSameTemplate(language: AppLanguage) async throws {
        _ = NSApplication.shared
        var windows: CFTypeRef?
        let app = AXUIElementCreateApplication(getpid())
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_RULE_CAPTURE"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "aides.rule.settings." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: preferences)
        localization.language = language
        let process = UserDefaults.standard
        let previous = process.volatileDomain(forName: UserDefaults.argumentDomain)
        var current = previous
        current["aides.language"] = language.rawValue
        process.setVolatileDomain(current, forName: UserDefaults.argumentDomain)
        defer { process.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        try await DesktopLocalization.$shared.withValue(localization) {
            typealias Value = ComponentJSON
            let zh = language == .simplifiedChinese
            let workspace = Workspace(preview: true)
            let area = Area(name: "School", icon: .book, sortOrder: 0)
            workspace.state.areas = [area]
            let binding = Value.object(["id": .string(UUID().uuidString), "area": .string(area.id.uuidString),
                "installation": .string("demo"), "entry": .string("study"), "kind": .string("connector"),
                "enabled": .bool(true), "operations": .array([.string("list")]),
                "version": .number(1), "name": .string(zh ? "学习计划" : "Study plan")])
            let schema = Value.object(["type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object([
                    "from": .object(["type": .string("string"), "format": .string("date"),
                                     "title": .string(zh ? "开始日期" : "Start date")]),
                    "limit": .object(["type": .string("integer"), "title": .string(zh ? "每次条数" : "Items per run"),
                                      "minimum": .number(1), "maximum": .number(50), "default": .number(5)])
                ])])
            let operation = Value.object(["id": .string("list"), "availability": .array([.string("automation")]),
                "effects": .array([.string("read")]), "input": schema, "name": .string(zh ? "列出任务" : "List tasks")])
            let first = Value.object(["id": .string("review"), "name": .string(zh ? "期末复习" : "Exam review"),
                "operation": .string("list"), "trigger": .string("manual"),
                "input": .object(["limit": .number(7), "from": .string("2028-02-29")])])
            let blocked = first.updating("operation", .string("other")).updating("id", .string("blocked"))
                .updating("name", .string(zh ? "其他科目" : "Other subjects"))
            let entry = Value.object(["operations": .array([operation, operation.updating("id", .string("other"))]),
                                      "automations": .array([first, blocked])])
            let package = Value.object(["id": .string("demo"), "connectors": .object(["study": entry])])
            let dataset = Value.object(["id": .string(UUID().uuidString), "area": .string(area.id.uuidString),
                "name": .string(zh ? "阅读资料" : "Reading material"), "documents": .bool(true), "revision": .number(3)])
            let copy = Value.object(["id": .string(UUID().uuidString), "binding": .string(dataset.fieldID),
                "name": .string(zh ? "第一学期复习计划与阅读范围.txt" : "First semester review and reading list.txt"),
                "version": .number(2)])
            let restricted = dataset.updating("sourceBound", .bool(true)).updating("id", .string(UUID().uuidString))
                .updating("name", .string(zh ? "课程档案" : "Course archive"))
            var requests = [ComponentClient.Payload]()
            let client = ComponentClient(area: area.id) { request in
                switch request["action"] {
                case .string("automate"): requests.append(request); return .object([:])
                case .string("catalog"): return .object(["revision": .number(1), "installations": .array([package]),
                    "bindings": .array([binding]), "datasets": .array([dataset, restricted]), "copies": .array([copy])])
                default: Issue.record("Unexpected request"); throw ServerError.invalidResponse
                }
            }
            await client.refresh()
            let scope = try #require(AreaDataScope(workspace, client: client, revision: 1))
            let type = DesktopTypography(ui: zh ? 20 : 13)
            let size = CGSize(width: zh ? 390 : 820, height: zh ? 654 : 746)
            @MainActor func show(_ content: some View) -> Panel {
                let body = content.frame(width: size.width, height: size.height)
                    .background(Color(nsColor: .windowBackgroundColor)).buttonStyle(.desktopFlat)
                    .desktopColors().defaultAppStorage(preferences)
                    .environment(\.desktopTypography, type).environment(\.colorScheme, zh ? .dark : .light)
                    .environment(\.locale, L10n.locale).font(type.uiFont(.body))
                let panel = Panel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.alphaValue = 0
                panel.ignoresMouseEvents = true
                panel.appearance = NSAppearance(named: zh ? .darkAqua : .aqua)
                panel.contentView = NSHostingView(rootView: body)
                panel.orderBack(nil)
                return panel
            }
            var closes = 0
            let editor = show(ComponentRuleEditor(workspace: workspace, client: client, pin: scope) { closes += 1 })
            let collections = show(ComponentDataSettings(workspace: workspace, client: client, revision: 1,
                confirmation: .constant(nil), error: .constant(nil)))
            defer { editor.close(); collections.close() }
            @MainActor func settle() async throws {
                try await Task.sleep(for: .milliseconds(135))
                editor.contentView?.layoutSubtreeIfNeeded()
                collections.contentView?.layoutSubtreeIfNeeded()
            }
            @MainActor func find(_ id: String, in panel: NSPanel) -> AnyObject? {
                guard let root = panel.contentView else { return nil }
                _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
                _ = root.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 20, y: 20)))
                var seen = Set<ObjectIdentifier>(), nodes: [AnyObject] = [root]
                while let node = nodes.popLast(), seen.count < 1000 {
                    guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                    if node.accessibilityIdentifier?() == id && node.accessibilityRole?() != .staticText { return node }
                    nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                return nil
            }
            @MainActor func press(_ id: String, in panel: NSPanel) async throws {
                let button = try #require(find(id, in: panel), "Missing control: \(id)")
                try #require(button.accessibilityPerformPress?() == true, "Disabled: \(id)")
                try await settle()
            }
            @MainActor func child<T: NSView>(_ type: T.Type, _ root: NSView?, id: String? = nil) -> T? {
                guard let root else { return nil }
                if let match = root as? T, id == nil || root.accessibilityIdentifier() == id { return match }
                return root.subviews.lazy.compactMap { child(type, $0, id: id) }.first
            }
            @MainActor func choose(_ id: String, index: Int) async throws {
                let trigger = try #require(child(DesktopPickerTrigger.self, editor.contentView, id: "area-automation-" + id))
                trigger.scrollToVisible(trigger.bounds)
                try await settle()
                try #require(trigger.visibleRect.height >= trigger.bounds.height - 1)
                try #require(trigger.accessibilityPerformShowMenu())
                let popup = try #require(editor.childWindows?.first as? DesktopPickerPanel)
                let rows = try #require(popup.contentView?.accessibilityChildren() as? [DesktopPickerButton])
                try #require(rows.count == 2)
                if id == "template" {
                    #expect(!rows[1].isAccessibilityEnabled())
                    #expect(!rows[1].accessibilityPerformPress())
                    #expect(requests.isEmpty && closes == 0)
                }
                try #require(rows[index].accessibilityPerformPress())
                try await settle()
            }
            @MainActor func capture(_ panel: NSPanel, _ stage: String) async throws {
                let root = try #require(panel.contentView)
                let scroll = try #require(child(NSScrollView.self, root))
                let doc = try #require(scroll.documentView)
                #expect(doc.bounds.width <= scroll.contentSize.width + 1)
                let end = max(0, doc.bounds.height - scroll.contentSize.height)
                let step = max(1, scroll.contentSize.height - 90)
                for page in 0...Int(ceil(end / step)) {
                    scroll.contentView.scroll(to: .init(x: 0, y: min(end, CGFloat(page) * step)))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await settle()
                    let image = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                    root.cacheDisplay(in: root.bounds, to: image)
                    let data = try #require(image.representation(using: .png, properties: [:]))
                    try data.write(to: directory.appending(path: "\(stage)-\(language.rawValue)-\(page).png"))
                }
            }
            try await settle()
            try await press("area-data-copies-" + dataset.fieldID, in: collections)
            try await press("area-data-manage-" + dataset.fieldID, in: collections)
            #expect(find("area-data-delete-" + dataset.fieldID, in: collections) != nil)
            #expect(find("area-data-open-" + restricted.fieldID, in: collections) == nil)
            try await capture(collections, "expanded")
            try await choose("source", index: 1)
            try await choose("operation", index: 1)
            let date = "component-configuration-from"
            try #require(find(date + "-set", in: editor) != nil)
            try await capture(editor, "empty")
            try await choose("template", index: 0)
            try await press(date + "-clear", in: editor)
            try #require(find(date + "-set", in: editor) != nil)
            try await choose("template", index: 0)
            try #require(find(date + "-clear", in: editor) != nil)
            try await capture(editor, "filled")
            #expect(requests.isEmpty && closes == 0)
            try await press("area-automation-save", in: editor)
            try #require(requests.count == 1 && closes == 1)
            #expect(requests[0]["binding"] == binding["id"])
            #expect(requests[0]["name"] == first["name"])
            #expect(requests[0]["operation"] == .string("list") && requests[0]["trigger"] == .string("manual"))
            #expect(requests[0]["input"] == first["input"])
            #expect(requests[0]["budget"] == .number(1) && requests[0]["model"] == nil)
        }
    }
}
#endif
