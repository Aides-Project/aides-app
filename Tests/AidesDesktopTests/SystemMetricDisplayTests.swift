import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct SystemMetricDisplayTests {
    private let page: ComponentJSON = .object([
        "title": .string("Monitor"), "presentationVersion": .number(3),
        "layout": .array([.object(["type": .string("text")])]),
        "dataSources": .array([.object(["id": .string("stats"), "operation": .string("snapshot")])])])

    @Test func presentationCopyPreservesRawMetricsAndResolvesPartialLanguages() throws {
        let en: ComponentJSON = .object(["ui.system.unavailable": .string("Unavailable"),
                                         "ui.system.collecting": .string("Collecting…"),
                                         "ui.system.paired": .string("Paired Mac")])
        let fr: ComponentJSON = .object(["ui.system.collecting": .string("Collecte…")])
        let page = try ComponentPage(page, tables: ["en": en, "fr": fr], preferences: ["fr"])
        let ready: ComponentJSON = .object(["timestamp": .string("2026-12-23T01:02:03Z"),
            "device": .string("paired"), "cpuStatus": .string("ready"), "cpuPercent": .number(0),
            "windowMs": .number(5000), "memoryUsedBytes": .number(1_500_000_000),
            "volumeAvailableBytes": .number(0)])
        let first = ComponentJSON.object(["cpuStatus": .string("collecting")])
        let absent = ComponentJSON.object(["cpuStatus": .string("unavailable")])
        let payload = ["stats": ComponentJSON.object(["items": .array([ready, first, absent])])]
        let display = SystemMetricDisplay.values(payload, page: page, locale: Locale(identifier: "en_US"))
        let rows = try #require(display["stats"]?.items("items"))
        #expect(rows.count == 3)
        #expect(rows[0].text("device") == "Paired Mac")
        let iso = try Date(ready.text("timestamp"), strategy: .iso8601)
        let dateStyle = Date.FormatStyle(date: .abbreviated, time: .standard, locale: Locale(identifier: "en_US"))
        #expect(rows[0].text("timestamp") == iso.formatted(dateStyle))
        #expect(rows[0].text("cpuPercent") == "0%")
        #expect(rows[0].text("windowMs") == "5,000 ms")
        #expect(rows[0].text("memoryUsedBytes") == "1.5 GB")
        let french = SystemMetricDisplay.values(payload, page: page, locale: Locale(identifier: "fr_FR"))
        #expect(french["stats"]?.items("items").first?.text("memoryUsedBytes") == "1,5 GB")
        let host = SystemMetricDisplay.values(payload, page: page)
        #expect(host["stats"]?.items("items").first?.text("memoryUsedBytes") == 1.5.formatted(.number.locale(L10n.locale)) + " GB")
        #expect(rows[0].text("volumeAvailableBytes") == "0 GB")
        #expect(rows[1].text("cpuPercent") == "Collecte…")
        #expect(rows[1]["memoryUsedBytes"] == nil)
        #expect(rows[2].text("cpuPercent") == "Unavailable")
        #expect(payload["stats"]?.items("items").first == ready)
        #expect(payload["stats"]?.items("items").last?["cpuPercent"] == nil)
    }

    @Test func previewMatchesTheDeclaredConnectorNotThePackageNameOrFieldShape() throws {
        var files = [
            "component.json": Data(#"{"id":"demo","connectors":[{"id":"m","entry":"connector/m.json"}],"views":[{"entry":"views/demo.json","requires":["connector:m"]}]}"#.utf8),
            "connector/m.json": Data(#"{"operations":[{"id":"snapshot","execution":{"adapter":"host","capability":"system","version":1,"action":"sample"}}]}"#.utf8)]
        #expect(SystemMetricDisplay.preview(page, entry: "views/demo.json", files: files))
        #expect(!SystemMetricDisplay.preview(page, entry: "views/other.json", files: files))
        files["connector/m.json"] = Data(#"{"operations":[{"id":"snapshot","execution":{"adapter":"host","capability":"system","version":1,"action":"ocr"}}]}"#.utf8)
        #expect(!SystemMetricDisplay.preview(page, entry: "views/demo.json", files: files))
    }

    #if DEBUG
    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MONITOR_FIXTURE"] != nil))
    func nativeMonitorPreviews() throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["AIDES_MONITOR_FIXTURE"]))
        let folder = URL(fileURLWithPath: try #require(env["AIDES_MONITOR_EVIDENCE"]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let alternate = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: root.appending(path: "packet"), to: alternate)
        defer { try? FileManager.default.removeItem(at: alternate) }
        let titles = ["view.overview.name": "Ressources", "widget.summary.name": "Système"]
        try JSONEncoder().encode(titles).write(to: alternate.appending(path: "locales/fr.json"), options: .withoutOverwriting)
        let suite = "aides.monitor." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let language = DesktopLocalization(preferences: prefs)
        try DesktopLocalization.$shared.withValue(language) {
            for (kind, name) in [("views","overview"), ("widgets","summary")] {
                let widget = kind == "widgets"
                let states = ["normal", "empty", "error", "denied"]
                let previews = states.flatMap { [("en", $0), ("zh-Hans", $0)] } + [("fr", "normal")]
                for (tag, mode) in previews {
                    let dark = tag == "zh-Hans"
                    language.language = dark ? .simplifiedChinese : .english
                    let packet = tag == "fr" ? alternate : root.appending(path: "packet")
                    let source = packet.appending(path: "\(kind)/\(name).json")
                    let args = ["--component-preview", source.path, "--component-language", tag, "--state", mode,
                                "--fixture", root.appending(path: name + ".json").path]
                    let preview = try ComponentPreview.Fixture(arguments: args)
                    if mode == "normal" {
                        let row = try #require(preview.displayData["samples"]?.items("items").first)
                        #expect(row.text("cpuPercent") == (widget ? preview.page.copy.message("ui.system.collecting") : "33%"))
                        let raw = try #require(preview.data["samples"]?.items("items").first?.text("timestamp"))
                        let date = try Date(raw, strategy: .iso8601)
                        #expect(row.text("timestamp") == date.formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: L10n.locale)))
                        if tag == "fr" {
                            #expect(preview.page.title == (widget ? "Système" : "Ressources"))
                            #expect(row.text("pressure") == "Normal")
                            #expect(row.text("device") == (widget ? "Workspace host" : "Paired Mac"))
                        }
                    } else {
                        #expect(preview.displayData.isEmpty && preview.data.isEmpty)
                    }
                    let typography = DesktopTypography(ui: dark ? 18 : 14)
                    let view = NSHostingView(rootView: ComponentPreview(arguments: args).previewContent
                        .frame(width: widget ? 344 : (dark ? 460 : 780))
                        .environment(\.desktopTypography, typography).font(typography.uiFont(.body))
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .background(Color(nsColor: .windowBackgroundColor)))
                    let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                          styleMask: .borderless, backing: .buffered, defer: false)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.contentView = view
                    view.layoutSubtreeIfNeeded()
                    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                    view.cacheDisplay(in: view.bounds, to: image)
                    let bytes = try #require(image.representation(using: .png, properties: [:]))
                    let suffix = mode == "normal" ? "" : "-" + mode
                    try bytes.write(to: folder.appending(path: name + "-" + tag + suffix + ".png"))
                }
            }
        }
    }
    #endif
}
