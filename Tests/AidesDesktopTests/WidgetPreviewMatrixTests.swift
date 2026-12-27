#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

/// AIDES_WIDGET_PREVIEW_ROOT contains comp-*/component directories.
/// AIDES_WIDGET_PREVIEW_OUTPUT must be a fresh evidence directory.
/// Set AIDES_WIDGET_PREVIEW_STRICT=1 to require migrated samples in both
/// languages. Read each package once, including those without widgets.
/// Neither a live panel nor a workspace client is instantiated.
@MainActor
struct WidgetPreviewMatrixTests {
    private struct Package: Encodable {
        let repo, id, version: String
        let widgets: [String]
        let sha256: [String: String]
    }

    private struct AXNode: Encodable {
        let depth: Int
        let role: String
        let text: String
    }

    private struct Capture: Encodable {
        let repo, component, version, widget, path, language, size, state: String
        let width, height: CGFloat
        let dark: Bool
        let uiSize: CGFloat
        let declaredSample: Bool
        let ax: [AXNode]
        let screenshot: String?
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_WIDGET_PREVIEW_ROOT"] != nil))
    func renderPackages() throws {
        let environment = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(environment["AIDES_WIDGET_PREVIEW_ROOT"]))
        let output = URL(fileURLWithPath: try #require(environment["AIDES_WIDGET_PREVIEW_OUTPUT"]))
        let strict = environment["AIDES_WIDGET_PREVIEW_STRICT"] == "1"
        let manager = FileManager.default
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(try manager.contentsOfDirectory(atPath: output.path).isEmpty)
        let repos = try manager.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("comp-") }.sorted()
        try #require(!repos.isEmpty)
        let app = NSApplication.shared
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows) != .success {
            app.finishLaunching()
        }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 384, height: 384),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var packages = [Package]()
        var captures = [Capture]()
        for repo in repos {
            do {
                let folder = root.appending(path: repo).appending(path: "component")
                let files = try LocalImport(at: folder).files
                func json(_ path: String) throws -> ComponentJSON {
                    try ComponentJSONDocument.decode(try #require(files[path]), path: path)
                }
                let manifest = try json("component.json")
                try #require(manifest["widgets"] == nil || manifest["widgets"]?.arrayValue != nil)
                let entries = manifest.items("widgets")
                let checked = files.filter { path, _ in
                    path == "component.json" || path.hasPrefix("widgets/") || path.hasPrefix("locales/")
                }
                let package = Package(repo: repo, id: manifest.fieldID, version: manifest.text("version"),
                                      widgets: entries.map(\.fieldID), sha256: checked.mapValues(LocalImport.digest))
                try #require(!package.id.isEmpty && !package.version.isEmpty)
                try #require(Set(package.widgets).count == entries.count)
                packages.append(package)
                var tables = [String: ComponentJSON]()
                for path in files.keys where path.hasPrefix("locales/") && path.hasSuffix(".json") {
                    tables[String(path.dropFirst(8).dropLast(5))] = try json(path)
                }
                for item in entries {
                    let path = item.text("entry")
                    try #require(!item.fieldID.isEmpty && path.hasPrefix("widgets/"))
                    let content = try json(path)
                    let presentation = try WidgetPresentation.parse(content)
                    if strict { #expect(presentation != nil, "Missing sample \(repo)/\(path)") }
                    for language in ["en", "zh-Hans"] {
                        if strict, let presentation {
                            let missing = presentation.messageKeys.filter { tables[language]?[$0] == nil }
                            #expect(missing.isEmpty, "Missing \(language) sample text \(repo)/\(path): \(missing)")
                        }
                        let page = try ComponentPage(content, tables: tables, preferences: [language])
                        let widget = ComponentPreview.Widget(component: package.id, entry: item.fieldID, page: page)
                        #expect(!page.title.isEmpty && page.title != "—")
                        for size in WidgetGridSize.allCases {
                            for state in [WidgetFaceState.normal, .empty, .error, .denied] {
                                let capture = try autoreleasepool {
                                    let model = widget.sample(size: size, state: state)
                                    try #require(model.state == state && model.size == size)
                                    #expect(!model.accessibilityLabel.contains("@l10n:"))
                                    if state == .normal {
                                        #expect(!model.rows.isEmpty && model.rows.count <= WidgetPresentation.rowLimit(for: size))
                                    } else {
                                        #expect(model.rows.isEmpty && model.trend.isEmpty && model.message != nil)
                                    }
                                    return try render(model, in: window, output: output, package: package,
                                                      entry: item, language: language, index: captures.count,
                                                      declaredSample: presentation != nil)
                                }
                                captures.append(capture)
                            }
                        }
                    }
                }
                print("Previewed", repo, entries.count, "widgets")
            } catch {
                Issue.record("Failed to render \(repo) after \(captures.count) captures: \(error)")
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(packages).write(to: output.appending(path: "packages.json"), options: .withoutOverwriting)
        try encoder.encode(captures).write(to: output.appending(path: "matrix.json"), options: .withoutOverwriting)
        #expect(packages.count == repos.count && Set(packages.map(\.id)).count == repos.count)
        let count = packages.reduce(0) { $0 + $1.widgets.count }
        #expect(count > 0 && captures.count == count * 3 * 4 * 2)
        let legacy = captures.filter { !$0.declaredSample }.count
        print("Widget matrix", packages.count, "packages", count, "entries", captures.count, "captures", legacy, "legacy")
    }

    private func render(_ model: WidgetFaceModel, in window: NSWindow, output: URL, package: Package,
                        entry: ComponentJSON, language: String, index: Int, declaredSample: Bool) throws -> Capture {
        let dark = language == "zh-Hans"
        let type = DesktopTypography(ui: dark ? 20 : 13)
        let card = ComponentPreview.Card(model: model)
            .environment(\.locale, Locale(identifier: language))
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.desktopTypography, type)
            .environment(\.displayScale, 1)
        let host = NSHostingView(rootView: card)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        let expected = WidgetGridGeometry(width: 384).size(for: model.size)
        window.setContentSize(expected)
        host.layoutSubtreeIfNeeded()
        try #require(!window.isVisible && host.bounds.size == expected && host.fittingSize == expected)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let tree = accessibilityTree(host, in: window)
        let text = tree.map(\.text).joined(separator: "\n")
        #expect(text.contains(model.accessibilityLabel), "AX \(package.id)/\(entry.fieldID) \(index)")
        #expect(tree.allSatisfy { ["AXGroup", "AXStaticText"].contains($0.role) })
        var screenshot: String?
        if model.state == .normal || index < 24 {
            let name = "widget-\(index).png"
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: output.appending(path: name), options: .withoutOverwriting)
            screenshot = name
        }
        return Capture(repo: package.repo, component: package.id, version: package.version, widget: entry.fieldID,
                       path: entry.text("entry"), language: language, size: model.size.rawValue, state: model.state.rawValue,
                       width: expected.width, height: expected.height, dark: dark, uiSize: type.uiSize,
                       declaredSample: declaredSample, ax: tree, screenshot: screenshot)
    }

    private func accessibilityTree(_ host: NSView, in window: NSWindow) -> [AXNode] {
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: .init(x: 20, y: 20)))
        var result = [AXNode]()
        var stack: [(AnyObject, Int)] = [(host, 0)]
        var seen = Set<ObjectIdentifier>()
        while let (item, depth) = stack.popLast(), seen.count < 64 {
            guard seen.insert(ObjectIdentifier(item)).inserted else { continue }
            let label = item.accessibilityLabel?() ?? item.accessibilityTitle?()
                ?? (item as? NSAccessibilityProtocol)?.accessibilityValue() as? String ?? ""
            result.append(AXNode(depth: depth, role: item.accessibilityRole?()?.rawValue ?? "", text: label))
            stack += (item.accessibilityChildren?() ?? []).reversed().map { ($0 as AnyObject, depth + 1) }
        }
        return result
    }
}
#endif
