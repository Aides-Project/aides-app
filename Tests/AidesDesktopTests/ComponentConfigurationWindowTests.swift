#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// The same component used for package validation. The only catalog and bind
/// requests in these tests terminate in the synthetic transport below.
@MainActor
struct ComponentConfigurationWindowTests {
    private typealias JSON = ComponentJSON

    // Separate synthetic imports. Never modify the checked-in package or
    // change a locale table under an existing installation/generation.
    private enum Variant: String {
        case original, traditional, missingCollection, arabic

        var tag: String? {
            switch self {
            case .original: nil
            case .traditional, .missingCollection: "zh-Hant"
            case .arabic: "ar"
            }
        }

        func addingLocale(to files: inout [String: Data]) throws {
            guard let tag else { return }
            var messages = self == .arabic ? [
                "guide.title": "سجل القراءة", "guide.body": "افتح مصدر سجل القراءة لتعديل إعداداته.",
                "field.library": "رمز المكتبة", "hint.library": "احتفظ بالأصفار في البداية، مثل 007.",
                "field.notes": "تضمين الملاحظات", "field.threshold": "إزاحة التذكير بالأيام",
                "field.ratio": "هدف القراءة", "field.price": "حد السعر", "field.style": "حجم الورق",
                "field.labels": "الوسوم", "field.columns": "المعرّفات", "field.day": "تاريخ البدء",
                "field.instant": "وقت الإغلاق", "field.collection": "قائمة القراءة", "field.related": "المجموعات ذات الصلة"
            ] : [
                "guide.title": "閱讀紀錄", "guide.body": "打開閱讀紀錄的來源即可編輯設定。",
                "field.library": "圖書館編號", "hint.library": "請保留開頭的零，例如 007。",
                "field.notes": "包含筆記", "field.threshold": "提醒偏移天數",
                "field.ratio": "閱讀目標比例", "field.price": "價格上限", "field.style": "紙張大小",
                "field.labels": "標籤", "field.columns": "識別碼", "field.day": "開始日期",
                "field.instant": "截止時間", "field.collection": "閱讀清單", "field.related": "相關集合"
            ]
            let english = try #require(files["locales/en.json"])
            let keys = try JSONDecoder().decode([String: String].self, from: english).keys
            try #require(Set(messages.keys) == Set(keys))
            if self == .missingCollection { messages["field.collection"] = nil }
            files["locales/" + tag + ".json"] = try JSONEncoder().encode(messages)
        }
    }

    @MainActor private struct Example {
        let area = Area(name: "Atlas", icon: .book, sortOrder: 0)
        let item, entry, schema, binding: JSON

        init(_ variant: Variant = .original) throws {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appending(path: "Fixtures/ComponentSettings")
            let paths = ["component.json", "connectors/reading.json", "views/guide.json",
                         "locales/en.json", "locales/zh-Hans.json"]
            var files = try Dictionary(uniqueKeysWithValues: paths.map {
                ($0, try Data(contentsOf: root.appending(path: $0)))
            })
            try variant.addingLocale(to: &files)
            let locales = try ComponentMessages.preflight(files).tables
            func read(_ path: String) throws -> JSON {
                try ComponentJSONDocument.decode(#require(files[path]), path: path)
            }
            let manifest = try read("component.json")
            let source = try #require(manifest.items("connectors").first)
            let definition = try read("connectors/reading.json")
            let package = JSON.object([
                "id": .string(UUID().uuidString), "generation": .string(UUID().uuidString),
                "memberAreas": .array([.string(area.id.uuidString)]), "source": .string("local"),
                "manifest": manifest, "connectors": .object([source.fieldID: definition]),
                "locales": .object(locales)
            ])
            entry = source
            item = package
            schema = try #require(ComponentSettingsEntry.configuration(package, kind: "connector", entry: source.fieldID))
            let settings = JSON.object([
                "libraryID": .string("007"), "threshold": .number(-8), "price": .string("12.50"),
                "atTime": .string("2030-09-17T12:34:00Z"), "labels": .array([.string("Atlas"), .string("Aster")])
            ])
            binding = BindingDraft(area: area.id, installation: package.fieldID, kind: "connector", entry: source).value
                .updating("id", .string(UUID().uuidString)).updating("version", .number(1))
                .updating("operations", .array([.string("list")])).updating("configuration", settings)
        }

        func collections(chinese: Bool) -> [JSON] {
            let name = chinese ? "博物馆与公共图书馆联合阅读计划参考书目" : "Museum and public library summer reading collection"
            return ["11111111", "22222222", "33333333"].map { prefix in
                .object(["id": .string(prefix + "-3076-4101-8C09-B533748E0401"),
                         "area": .string(area.id.uuidString), "name": .string(name),
                         "quarantined": .bool(prefix == "33333333")])
            }
        }
    }

    @Test func openingTheFormDoesNotPickDatesOrReferences() async throws {
        let example = try Example()
        let initial = try #require(example.binding["configuration"])
        let expected = initial.updating("columns", .array([.string("ISBN")])).updating("showNotes", .bool(false))
            .updating("ratio", .number(0.5)).updating("style", .string("A5"))
        var draft = initial
        let form = Form {
            ComponentConfiguration(schema: example.schema, value: Binding(get: { draft }, set: { draft = $0 }),
                                   references: ["dataset": example.collections(chinese: false)],
                                   copy: example.item.componentCopy)
        }.formStyle(.desktopSettings).componentSettingsStyle().frame(width: 390, height: 720)
        let host = NSHostingView(rootView: form)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for _ in 0..<40 where draft != expected {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!window.isVisible)
        #expect(draft == expected)
    }

    /// Run separately, with AIDES_CONFIGURATION_WINDOWS set to a new output
    /// directory. No global events, other processes' windows or screen reads.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CONFIGURATION_WINDOWS"] != nil))
    func editSaveReopenAndCheckUnavailableSources() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_CONFIGURATION_WINDOWS"])
        try #require(path.hasPrefix("/") && !FileManager.default.fileExists(atPath: path))
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        // SwiftUI also resolves some labels outside the TaskLocal scope.
        let defaults = UserDefaults.standard, key = UserDefaults.argumentDomain
        let prior = defaults.volatileDomain(forName: key)
        defer { defaults.setVolatileDomain(prior, forName: key) }
        for language in AppLanguage.allCases {
            var domain = prior
            domain["aides.language"] = language.rawValue
            defaults.setVolatileDomain(domain, forName: key)
            let suite = "synthetic.configuration." + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let localization = DesktopLocalization(preferences: preferences)
            localization.language = language
            try await DesktopLocalization.$shared.withValue(localization) {
                for narrow in [false, true] {
                    try await edit(in: directory, preferences: preferences, language: language,
                                   narrow: narrow)
                }
                for variant in [Variant.traditional, .missingCollection, .arabic] where variant.tag == language.rawValue {
                    try await edit(in: directory, preferences: preferences, language: language,
                                   narrow: true, variant: variant)
                }
            }
        }
    }

    private func edit(in directory: URL, preferences: UserDefaults, language: AppLanguage, narrow: Bool,
                      variant: Variant = .original) async throws {
        let example = try Example(variant)
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.state.areas = [example.area]
        workspace.state.projects = []
        workspace.deviceID = UUID()
        let workspaceID = UUID()
        let collections = example.collections(chinese: language.legacyCatalogTag == "zh")
        @MainActor final class Catalog {
            var available: [JSON] = []
        }
        let catalog = Catalog()
        catalog.available = collections
        // This is an existing binding. Its values must not depend on whether
        // an editor applies defaults to a brand-new draft on first appearance.
        let savedSettings = try #require(example.binding["configuration"])
            .updating("columns", .array([.string("ISBN")])).updating("showNotes", .bool(false))
            .updating("ratio", .number(0.5)).updating("style", .string("A5"))
        var stored = example.binding.updating("configuration", savedSettings)
        var writes = [JSON]()
        var revision = 9
        let client = ComponentClient(area: example.area.id) { fields in
            if fields["action"] == .string("catalog") {
                return .object(["workspaceID": .string(workspaceID.uuidString), "memberships": .bool(true),
                                "revision": .number(Double(revision)), "areaEnabled": .bool(true),
                                "installations": .array([example.item]), "bindings": .array([stored]),
                                "datasets": .array(catalog.available)])
            }
            guard fields["action"] == .string("bind"), let request = fields["binding"],
                  fields["revision"]?.intValue == revision else { throw ServerError.invalidResponse }
            writes.append(request)
            stored = request.updating("version", .number(2))
            revision += 1
            return .object([:])
        }
        await client.refresh(force: true)
        let dark = narrow != (language.legacyCatalogTag == "zh")
        let mode = dark ? ColorScheme.dark : .light
        let size = CGSize(width: narrow ? 390 : 720, height: narrow ? 736 : 850)
        let type = DesktopTypography(ui: narrow ? 20 : 13)
        let suffix = variant == .original ? "" : "-" + variant.rawValue
        let prefix = language.rawValue + suffix + (dark ? "-dark-" : "-light-") + String(Int(size.width))
        // The host keeps its own language even when one field or the entire
        // component falls back to English. No locale enters the saved binding.
        let tag = variant.tag ?? (language == .simplifiedChinese ? "zh-Hans" : "en")
        let table = try #require(example.item["locales"]?[tag])
        let day = try #require(table["field.day"]?.stringValue)
        if variant == .missingCollection { #expect(table["field.collection"] == nil) }
        let collectionTag = variant == .missingCollection ? "en" : tag
        let collection = try #require(example.item["locales"]?[collectionTag]?["field.collection"]?.stringValue)
        let direction: LayoutDirection = variant == .arabic ? .rightToLeft : .leftToRight
        #expect(example.item.componentCopy.languages.first == tag)
        #expect(example.item.componentCopy.direction == direction)
        if variant == .arabic { #expect(language.layoutDirection == .rightToLeft) }
        var closed = 0
        let field = "component-configuration-"
        for step in ["edit", "reopened", "expired"] {
            if step == "expired" {
                catalog.available = [collections[2]]
                stored = stored.updating("configuration", stored["configuration"]?.updating("onDay", .string("2030-02-30")))
                revision += 1
                await client.refresh(force: true)
            }
            let session = try #require(ComponentBindingSession(client: client, revision: revision, item: example.item,
                entry: example.entry, kind: "connector", existing: client.bindings.first))
            let editor = ComponentBindingEditor(workspace: workspace, client: client, revision: revision,
                item: session.item, entry: session.entry, draft: session.draft, pending: [], close: { closed += 1 })
                .frame(width: size.width, height: size.height)
                .background(DesktopSurface.content(in: mode)).desktopColors().defaultAppStorage(preferences)
                .environment(\.desktopTypography, type).environment(\.colorScheme, mode).environment(\.locale, L10n.locale)
                .environment(\.layoutDirection, language.layoutDirection)
                .font(type.uiFont(.body))
            let host = NSHostingView(rootView: editor)
            let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.close() }

            @MainActor func settle(_ ready: @MainActor () -> Bool = { true },
                                   at source: Testing.SourceLocation = #_sourceLocation) async throws {
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(60))
                    host.layoutSubtreeIfNeeded()
                    if ready() { return }
                }
                try #require(ready(), sourceLocation: source)
            }
            @MainActor func elements() -> [AnyObject] {
                var windows: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
                _ = host.accessibilityHitTest(panel.convertPoint(toScreen: .init(x: 10, y: 10)))
                var pending: [AnyObject] = [host], seen = Set<ObjectIdentifier>()
                var result: [AnyObject] = []
                while let item = pending.popLast(), seen.count < 1500 {
                    guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
                    result.append(item)
                    pending += (item.accessibilityChildren?() ?? []).map { $0 as AnyObject }
                }
                return result
            }
            @MainActor func node(_ id: String) -> AnyObject? {
                elements().first { item in
                    item.accessibilityIdentifier?() == id && item.accessibilityRole?() != .staticText
                }
            }
            @MainActor func press(_ id: String, at source: Testing.SourceLocation = #_sourceLocation) async throws {
                do {
                    try await settle({ node(id)?.isAccessibilityEnabled?() == true }, at: source)
                } catch {
                    let identifiers = elements().compactMap { $0.accessibilityIdentifier?() }
                    print("Missing or disabled \(id); present controls \(identifiers)")
                    throw error
                }
                let control = try #require(node(id))
                try #require(control.accessibilityPerformPress?() == true, "Could not press \(id)", sourceLocation: source)
            }
            @MainActor func find(_ view: NSView) -> DesktopPickerTrigger? {
                if let picker = view as? DesktopPickerTrigger, picker.accessibilityIdentifier() == field + "collection" {
                    return picker
                }
                for child in view.subviews {
                    if let found = find(child) { return found }
                }
                return nil
            }
            try await settle { (find(host)?.enclosingScrollView?.documentView?.bounds.height ?? 0) > 0 }
            let picker = try #require(find(host))
            #expect(picker.accessibilityLabel() == collection)
            let scroll = try #require(picker.enclosingScrollView)
            let document = try #require(scroll.documentView)
            @MainActor func pages(_ state: String) async throws {
                try await settle()
                try #require(host.bounds.size == size)
                let limit = max(0, document.bounds.height - scroll.contentSize.height)
                let stride = max(1, scroll.contentSize.height - 88)
                let last = Int(ceil(limit / stride))
                try #require(last < 12)
                for index in 0...last {
                    scroll.contentView.scroll(to: .init(x: 0, y: min(limit, CGFloat(index) * stride)))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await settle()
                    let pixels = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: pixels)
                    let png = try #require(pixels.representation(using: .png, properties: [:]))
                    try png.write(to: directory.appending(path: "\(prefix)-\(state)-\(index).png"), options: .withoutOverwriting)
                }
                #expect(document.bounds.width <= scroll.contentSize.width + 1)
            }
            if step == "expired" {
                try await settle { node("component-binding-save")?.isAccessibilityEnabled?() == false }
                try await pages(step)
                #expect(stored["configuration"]?["onDay"] == .string("2030-02-30"))
                #expect(stored["configuration"]?["collection"] == collections[1]["id"])
                try await press("component-binding-cancel")
                try await settle { closed == 3 }
            } else if step == "reopened" {
                #expect((picker.accessibilityValue() as? String)?.contains("22222222") == true)
                try await press("component-binding-cancel")
                try await settle { closed == 2 }
            } else {
                try await pages("initial")
                #expect(picker.accessibilityValue() as? String == L10n.text("None", language: language))
                picker.scrollToVisible(picker.bounds)
                try await settle()
                let before = picker.accessibilityValue() as? String
                for code: UInt16 in [119, 53, 119, 36] { // End, Escape, End, Return
                    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                        characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
                    picker.keyDown(with: event)
                    for child in panel.childWindows ?? [] {
                        child.alphaValue = 0
                        child.ignoresMouseEvents = true
                    }
                    try await settle()
                    if code == 53 {
                        #expect(picker.accessibilityValue() as? String == before)
                        #expect(panel.firstResponder === picker && !picker.isAccessibilityExpanded())
                    }
                }
                try await settle { (picker.accessibilityValue() as? String)?.contains("22222222") == true }
                let dateButton = try #require(node(field + "onDay-set"))
                let expectedDateLabel = day + ", " + L10n.text("Use today", language: language)
                #expect(dateButton.accessibilityLabel?() == expectedDateLabel ||
                        dateButton.accessibilityTitle?() == expectedDateLabel)
                try await press(field + "onDay-set")
                try await press(field + "onDay-clear")
                try await press(field + "columns")
                try await press(field + "columns-option-1")
                try await press(field + "columns")
                try await settle { node(field + "columns-option-1") == nil }
                try await press(field + "columns")
                try await press(field + "related")
                @MainActor func selected(_ row: Int) -> Bool? {
                    let value = node(field + "related-option-\(row)")?.accessibilityValue?() as Any?
                    return (value as? NSNumber)?.boolValue
                }
                try await settle { selected(0) == false && selected(1) == false }
                try await press(field + "related-option-0")
                try await settle { selected(0) == true && selected(1) == false }
                print("\(prefix) AX related [off, off] → [on, off]")
                try await pages("expanded")
                #expect(writes.isEmpty && closed == 0)
                try await press("component-binding-save")
                try await settle { closed == 1 }
                let expected = savedSettings
                    .updating("collection", collections[1]["id"]).updating("related", .array([.string(collections[0].fieldID)]))
                    .updating("columns", .array([.string("ISBN"), .string("ISSN")]))
                #expect(writes == [example.binding.updating("configuration", expected)])
            }
        }
        #expect(writes.count == 1)
    }
}
#endif
