#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// Opt in with a directory containing index.json (packages with id/views/widgets),
/// one verified unpacked package per ID, <id>-samples/{views,widgets}/*.json
/// and a deliberately partial <id>-fr.json. No accounts or live server required.
@MainActor
struct ComponentWindowMatrixTests {
    private struct Scenario {
        let language: AppLanguage
        let dark: Bool
        let large: Bool
        var mode = "normal"
        var name: String {
            [language.rawValue, dark ? "dark" : "light", large ? "large" : "default", mode].joined(separator: "-")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WINDOW_MATRIX"] != nil))
    func packageWindows() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_WINDOW_MATRIX"]))
        func read(_ name: String) throws -> ComponentJSON {
            let url = root.appending(path: name)
            return try ComponentJSONDocument.decode(Data(contentsOf: url), path: name)
        }
        let prefsName = "desktop.window-matrix-" + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: prefsName))
        defer { prefs.removePersistentDomain(forName: prefsName) }
        let settings = DesktopLocalization(preferences: prefs)
        let rows = try read("index.json").items("packages")
        try #require(!rows.isEmpty && Set(rows.map(\.fieldID)).count == rows.count)
        let variants = [
            Scenario(language: .english, dark: false, large: false),
            Scenario(language: .simplifiedChinese, dark: true, large: false),
            Scenario(language: .english, dark: true, large: true),
            Scenario(language: .simplifiedChinese, dark: false, large: true),
            Scenario(language: .english, dark: false, large: true, mode: "empty"),
            Scenario(language: .simplifiedChinese, dark: true, large: true, mode: "error"),
            Scenario(language: .english, dark: true, large: true, mode: "denied")
        ]
        try await DesktopLocalization.$shared.withValue(settings) {
            for row in rows {
                let id = row.fieldID
                try #require(!id.isEmpty && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" })
                let manifest = try read(id + "/component.json")
                try #require(manifest.fieldID == id)
                let french = try read(id + "-fr.json")
                let fragment = try #require(french.objectValue?.first)
                for group in ["views", "widgets"] {
                    let entries = manifest.items(group)
                    try #require(entries.count == row[group]?.intValue)
                    for entry in entries {
                        try #require(!entry.fieldID.isEmpty && !entry.fieldID.contains("/") && !entry.fieldID.contains(".."))
                        let path = entry.text("entry")
                        try #require(path.hasPrefix(group + "/") && !path.contains(".."))
                        let source = root.appending(path: id + "/" + path)
                        let sample = root.appending(path: id + "-samples/" + path)
                        let directory = root.appending(path: "images/" + id + "/" + group + "/" + entry.fieldID)
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        for variant in variants {
                            settings.language = variant.language
                            let args = ["--component-preview", source.path, "--component-language", variant.language.rawValue,
                                        "--fixture", sample.path, "--state", variant.mode]
                            let fixture = try ComponentPreview.Fixture(arguments: args)
                            let page = fixture.page
                            try #require(page.copy.languages.first == variant.language.rawValue)
                            #expect(!page.title.isEmpty && page.title != "—" && !page.title.contains("@l10n:"))
                            if variant.mode == "normal" {
                                #expect(Set(fixture.data.keys) == Set(page.sources.map(\.fieldID)))
                            } else {
                                #expect(fixture.data.isEmpty)
                            }
                            if variant.name == variants[0].name {
                                var tables = page.copy.tables
                                tables["fr"] = french
                                let fallback = try ComponentPage(page.content, tables: tables, preferences: ["fr-CA"])
                                #expect(fallback.copy.message(fragment.key) == fragment.value.stringValue)
                                let titleKey = page.content.text("title")
                                let expectedTitle = titleKey == "@l10n:" + fragment.key ? fragment.value.stringValue : page.title
                                #expect(fallback.title == expectedTitle)
                                let english = try #require(tables["en"]?.objectValue)
                                let untranslated = try #require(english.first { $0.key != fragment.key && $0.value.stringValue != nil })
                                #expect(fallback.copy.message(untranslated.key) == untranslated.value.stringValue)
                            }
                            let width: CGFloat = group == "widgets" ? (variant.large ? 300 : 390) : (variant.large ? 420 : 800)
                            if variant.mode == "normal", variant.large {
                                try await captureExpanded(fixture, scenario: variant, width: width, directory: directory)
                            }
                            let output = directory.appending(path: variant.name + ".png")
                            try await capture(ComponentPreview(arguments: args).previewContent, scenario: variant, width: width, file: output)
                        }
                        print("Verified native preview", id, path, variants.count)
                    }
                }
            }
        }
    }

    /// Also render conditionally visible content. Binding is read-only here and
    /// the callbacks must remain silent. Interaction itself is tested separately.
    private func captureExpanded(_ fixture: ComponentPreview.Fixture, scenario: Scenario,
                                 width: CGFloat, directory: URL) async throws {
        let page = fixture.page
        func groups(_ nodes: [ComponentJSON]) -> Set<String> {
            nodes.reduce(into: []) { keys, node in
                if let key = node["visibleWhen"]?.stringValue { keys.insert(key) }
                keys.formUnion(groups(node.items("children")))
            }
        }
        let keys = groups(page.controls)
        guard !keys.isEmpty else { return }
        let defaults = page.content["state"] ?? .object([:])
        let values = keys.reduce(defaults) { $0.updating($1, .bool(true)) }
        let form = ComponentRenderer(page: page, data: fixture.displayData, state: .constant(values),
                                     perform: { _, _ in Issue.record("Unexpected action") },
                                     navigate: { _ in Issue.record("Unexpected navigation") }, preview: true,
                                     driveLabels:fixture.driveLabels, webDAVOperations:fixture.webDAVOperations)
        try await capture(form.padding(24), scenario: scenario, width: width,
                          file: directory.appending(path: scenario.language.rawValue + "-expanded.png"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WINDOW_MATRIX"] != nil))
    func dynamicPanelReads() async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_WINDOW_MATRIX"]))
            .appending(path: "statuses")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let area = UUID()
        let entry = ComponentJSON.object([
            "kind": .string("view"), "id": .string("sample"), "entry": .string("sample"),
            "enabled": .bool(true), "area": .string(area.uuidString), "version": .number(1),
            "installation": .string("local")
        ])
        let catalog = ComponentJSON.object(["revision": .number(1), "installations": .array([]),
                                            "bindings": .array([entry])])
        let page = ComponentJSON.object([
            "title": .string("Release summary"),
            "dataSources": .array(["deployments", "issues"].map {
                .object(["id": .string($0), "name": .string($0.capitalized), "operation": .string($0)])
            }),
            "layout": .array(["deployments", "issues"].map {
                .object(["type": .string("stat"), "title": .string($0.capitalized),
                         "source": .string($0), "fields": .array([.string("count")])])
            })
        ])
        let suite = "desktop.panel-status-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopLocalization(preferences: defaults)
        try await DesktopLocalization.$shared.withValue(settings) {
            for status in ["loading", "partial", "offline", "offline-zh", "limited", "conflict", "denied", "unknown", "revoked", "recovered"] {
                var calls = [String]()
                let client = ComponentClient(area: area) { payload in
                    switch payload["action"] {
                    case .string("catalog"): return catalog
                    case .string("page"):
                        calls.append("page")
                        if status == "loading" {
                            try await Task.sleep(for: .seconds(3))
                            throw CancellationError()
                        }
                        if status == "revoked" { throw ServerError.response(status: 403, message: "Revoked") }
                        return .object(["page": page])
                    case .string("invoke"):
                        try #require(payload["readOnly"] == .bool(true))
                        let op = try #require(payload["operation"]?.stringValue)
                        calls.append(op)
                        if op == "deployments" {
                            switch status {
                            case "partial": throw ServerError.invalidResponse
                            case "limited": throw ServerError.response(status: 429, message: "Too many requests")
                            case "conflict": throw ServerError.response(status: 409, message: "Reload before saving.")
                            case "unknown", "denied": return .object(["status": .string(status)])
                            default: break
                            }
                        }
                        if status.hasPrefix("offline") { throw URLError(.notConnectedToInternet) }
                        return .object(["status": .string("ok"), "data": .object(["count": .number(op == "issues" ? 3 : 9)])])
                    default:
                        Issue.record("Unexpected request")
                        throw ServerError.invalidResponse
                    }
                }
                await client.refresh()
                let language: AppLanguage = ["partial", "unknown", "revoked", "recovered", "offline-zh"].contains(status) ? .simplifiedChinese : .english
                settings.language = language
                let scenario = Scenario(language: language, dark: language == .simplifiedChinese, large: true)
                let panel = ComponentPanel(workspace: Workspace(preview: true), client: client, binding: entry,
                                           alias: "Release summary", label: "Local demo", inbox: nil, navigate: { _ in false },
                                           daySelection: .constant(nil))
                try await capture(panel.padding(20), scenario: scenario, width: 380,
                                  file: directory.appending(path: status + ".png"))
                let expected = ["loading", "revoked"].contains(status) ? ["page"] :
                    status == "unknown" ? ["page", "deployments"] : ["page", "deployments", "issues"]
                #expect(calls == expected)
            }
        }
    }

    private func capture(_ content: some View, scenario: Scenario, width: CGFloat, file: URL) async throws {
        let type = scenario.large ? DesktopTypography(ui: 20, code: 26, content: 28) : DesktopTypography()
        let accent = scenario.dark ? Color.orange : Color.blue
        let body = content
            .frame(width: width, alignment: .leading)
            .background(scenario.dark ? Color(white: 0.1) : Color.white)
            .font(type.uiFont(.body))
            .tint(accent)
            .environment(\.desktopAccent, DesktopAccent(accent))
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, scenario.dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: scenario.language.rawValue))
        let view = NSHostingView(rootView: body)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scenario.dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // This window is never ordered onto the desktop. Capture only its own content.
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
        #expect(!window.isVisible && view.bounds.width == width && view.bounds.height > 50)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let bytes = try #require(image.representation(using: .png, properties: [:]))
        try bytes.write(to: file)
    }
}
#endif
