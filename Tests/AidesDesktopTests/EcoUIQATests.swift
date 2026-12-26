#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// scripts/eco-uiqa.py prepares input from local packages. Use AIDES_ECO_UIQA_IDS=books,todoist
/// to split the run, AIDES_ECO_UIQA_SAVE=books/views/shelf to retain selected frames.
@MainActor
struct EcoUIQATests {
    private struct Variant {
        let language: AppLanguage
        let dark, large: Bool
        let mode: String
        var name: String {
            [language.rawValue, dark ? "dark" : "light", large ? "large" : "default", mode].joined(separator: "-")
        }
    }

    private let env = ProcessInfo.processInfo.environment
    private func list(_ key: String) -> Set<String> {
        Set((env[key] ?? "").split(separator: ",").map(String.init))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA"] != nil))
    func nativePackages() async throws {
        let root = URL(fileURLWithPath: try #require(env["AIDES_ECO_UIQA"]))
        func read(_ name: String) throws -> ComponentJSON {
            try ComponentJSONDocument.decode(Data(contentsOf: root.appending(path: name)), path: name)
        }
        let suite = "eco.uiqa." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: prefs)
        let packages = try read("index.json").items("packages")
        let ids = list("AIDES_ECO_UIQA_IDS")
        let save = list("AIDES_ECO_UIQA_SAVE")
        try #require(!packages.isEmpty && ids.isSubset(of: Set(packages.map(\.fieldID))))
        let output = root.appending(path: "run-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        print("UIQA output", output.path)
        let variants = ["normal", "empty", "error", "denied"].enumerated().flatMap { index, mode in
            [Variant(language: .english, dark: index % 2 == 1, large: index >= 2, mode: mode),
             Variant(language: .simplifiedChinese, dark: index % 2 == 0, large: index < 2, mode: mode)]
        } + [Variant(language: .english, dark: true, large: true, mode: "normal"),
             Variant(language: .simplifiedChinese, dark: false, large: false, mode: "normal")]
        let workspace = Workspace(preview: true)
        let client = ComponentClient(area: UUID()) { _ in
            Issue.record("Unexpected transport")
            throw ServerError.invalidResponse
        }
        try await DesktopLocalization.$shared.withValue(localization) {
            for package in packages where ids.isEmpty || ids.contains(package.fieldID) {
                let id = package.fieldID
                let manifest = try read(id + "/component.json")
                let item = ComponentJSON.object(["id": .string(id), "manifest": manifest, "locales": .object([
                    "en": try read(id + "/locales/en.json"), "zh-Hans": try read(id + "/locales/zh-Hans.json")
                ])])
                try #require(manifest.fieldID == id && !package.items("entries").isEmpty)
                var report = ["entry\tvariant\ttitle\twidth\theight"]
                for row in package.items("entries") {
                    let group = row.text("group")
                    let entry = try #require(manifest.items(group).first { $0.fieldID == row.fieldID })
                    let key = [id, group, row.fieldID].joined(separator: "/")
                    for variant in variants where group != "skills" || variant.mode == "normal" {
                        localization.language = variant.language
                        localization.componentLanguage = variant.language.rawValue
                        let width: CGFloat = group == "widgets" ? (variant.large ? 300 : 390) : (variant.large ? 420 : 820)
                        let image = save.contains(key) ? output.appending(path: key.replacingOccurrences(of: "/", with: "-")
                            + "-" + variant.name + ".png") : nil
                        let content: AnyView
                        let title: String
                        if group == "skills" {
                            title = item.displayName("skill", entry)
                            content = AnyView(ComponentEntrySettings(workspace: workspace, client: client, revision: 1,
                                item: item, entry: entry, kind: "skill", confirmation: .constant(nil), error: .constant(nil),
                                edit: { _ in Issue.record("Unexpected edit") }).padding(20))
                        } else {
                            let path = id + "/" + entry.text("entry")
                            let args = ["--component-preview", root.appending(path: path).path,
                                "--component-language", variant.language.rawValue, "--state", variant.mode,
                                "--fixture", root.appending(path: "samples/" + path).path]
                            let fixture = try ComponentPreview.Fixture(arguments: args)
                            try #require(fixture.page.copy.languages.first == variant.language.rawValue)
                            if variant.mode == "normal" {
                                #expect(Set(fixture.data.keys) == Set(fixture.page.sources.map(\.fieldID)))
                            } else { #expect(fixture.data.isEmpty) }
                            title = fixture.page.title
                            content = AnyView(ComponentPreview(arguments: args).previewContent)
                        }
                        #expect(!title.isEmpty && title != "—" && !title.contains("@l10n:"))
                        let height = try await render(content, variant, width, image)
                        report.append([key, variant.name, title, String(Int(width)), String(height)].joined(separator: "\t"))
                    }
                }
                try report.joined(separator: "\n").write(to: output.appending(path: id + ".tsv"), atomically: true, encoding: .utf8)
                print("UIQA", id, report.count - 1)
            }
        }
    }

    private func render(_ content: AnyView, _ variant: Variant, _ width: CGFloat, _ file: URL?) async throws -> Int {
        let type = variant.large ? DesktopTypography(ui: 20, code: 26, content: 28) : DesktopTypography()
        let body = content.frame(width: width, alignment: .leading)
            .background(variant.dark ? Color(white: 0.1) : Color.white)
            .font(type.uiFont(.body))
            .environment(\.desktopTypography, type)
            .environment(\.colorScheme, variant.dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: variant.language.rawValue))
        let host = NSHostingView(rootView: body)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: variant.dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        try #require(!window.isVisible && host.bounds.width == width && host.bounds.height > 30)
        try autoreleasepool {
            var frame = host.bounds
            frame.size.height = min(frame.height, file == nil ? 160 : 1600)
            if !host.isFlipped { frame.origin.y = host.bounds.maxY - frame.height }
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: frame))
            host.cacheDisplay(in: frame, to: bitmap)
            if let file {
                let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
                try bytes.write(to: file)
            }
        }
        return Int(host.bounds.height)
    }
}
#endif
