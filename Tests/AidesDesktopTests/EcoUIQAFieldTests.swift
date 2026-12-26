#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension EcoUIQATests {
    @MainActor @Observable fileprivate final class FieldDraft {
        var state: ComponentJSON = .object([:])
    }

    /// Exercise the native editor, rather than setting the final value on the
    /// binding. A focus transfer must commit the draft without firing Return.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_FIELDS"] != nil))
    func localizedFieldEdits() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_FIELDS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "eco.fields." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        let paths = ["research/views/crossref", "books/views/googlebooks", "books/views/openlibrary",
                     "movies/views/reference", "nutrition/views/usda", "youtube/views/search", "zotero/views/offline"]
        try await DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language
                localization.componentLanguage = language.rawValue
                var edits = 0
                for path in paths {
                    let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
                        root.appending(path: path + ".json").path, "--component-language", language.rawValue])
                    for field in fixture.page.controls where ["input", "search"].contains(field.text("type")) && field["action"] != nil {
                        try await editField(field, on: fixture.page, narrow: language == .simplifiedChinese)
                        print("Field", language.rawValue, path, field.fieldID, fixture.page.localize(field.text("title")))
                        edits += 1
                    }
                }
                #expect(edits == 11)
            }
        }
    }

    /// Exercise inputs nested inside package forms. Supply only synthetic values
    /// for the other required fields so Return can reach the renderer callback.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_FIELDS"] != nil))
    func groupFields() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_FIELDS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let suite = "group.fields." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let localization = DesktopLocalization(preferences: defaults)
        let forms = [
            "art/views/met": ["query", "objectID"],
            "blogger/views/blogger": ["label", "id"],
            "confluence/views/confluence": ["parent", "query", "id", "version"],
            "contacts/views/contacts": ["query"],
            "encyclopedia/views/wikidata": ["query", "qid"],
            "encyclopedia/views/wikipedia": ["query", "pageid"],
            "lark/views/feishu": ["resource", "query", "page"],
            "lark/views/lark": ["resource", "query", "page"],
            "miro/views/miro": ["resource"],
            "movies/views/reference": ["query", "page", "tmdbId"],
            "music/views/music": ["query"],
            "stripe/views/stripe": ["invoice", "payment"]
        ]
        func fields(_ nodes: [ComponentJSON]) -> [ComponentJSON] {
            nodes.flatMap { node -> [ComponentJSON] in
                if ["input", "search"].contains(node.text("type")), node["action"] != nil { return [node] }
                return fields(node.items("children"))
            }
        }
        try await DesktopLocalization.$shared.withValue(localization) {
            for language in [AppLanguage.english, .simplifiedChinese] {
                localization.language = language == .english ? .simplifiedChinese : .english
                localization.componentLanguage = language.rawValue
                for path in forms.keys.sorted() {
                    let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
                        root.appending(path: path + ".json").path, "--component-language", language.rawValue])
                    let page = fixture.page
                    try #require(page.copy.languages.first == language.rawValue)
                    let controls = fields(page.controls)
                    try #require(controls.map(\.fieldID).sorted() == forms[path]?.sorted())
                    var state = try #require(page.content["state"])
                    for key in ["resource", "id", "query"] where state[key] == .string("") {
                        state = state.updating(key, .string("42"))
                    }
                    for field in controls {
                        print("UIQA field", language.rawValue, path, field.fieldID, page.localize(field.text("title")))
                        try await editField(field, on: page, narrow: true, initial: state,
                            tab: path == "art/views/met" && field.fieldID == "query")
                    }
                }
            }
        }
    }

    private func editField(_ node: ComponentJSON, on page: ComponentPage, narrow: Bool,
                           initial: ComponentJSON? = nil, tab: Bool = false) async throws {
        let draft = FieldDraft()
        draft.state = (initial ?? page.content["state"] ?? .object([:])).updating(node.fieldID, .string("9876"))
        var calls = [String]()
        let renderer = ComponentRenderer(page: page, data: [:],
            state: Binding(get: { draft.state }, set: { draft.state = $0 }),
            perform: { action, _ in calls.append(action) }, navigate: { _ in Issue.record("Unexpected route") },
            preview: true)
        let type = narrow ? DesktopTypography(ui: 20, code: 26, content: 28) : DesktopTypography()
        let host = NSHostingView(rootView: renderer.padding().frame(width: narrow ? 420 : 820)
            .font(type.uiFont(.body)).environment(\.desktopTypography, type))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(110))
        func find(in parent: NSView) -> NSTextField? {
            if let field = parent as? NSTextField, field.isEditable, field.stringValue == "9876" { return field }
            return parent.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let input = try #require(find(in: host))
        let bounds = input.convert(input.bounds, to: host)
        #expect(bounds.width > 0 && bounds.minX >= 0 && bounds.maxX <= host.bounds.width)
        let title = page.localize(node.text("title"))
        try #require(!title.isEmpty && title != "—")
        try #require(window.makeFirstResponder(input))
        let editor = try #require(input.currentEditor() as? NSTextView)
        editor.insertText("23", replacementRange: NSRange(location: 0, length: 4))
        // Settle the first search field’s asynchronous focus and SwiftUI edit
        // transaction before issuing another key command.
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        #expect(draft.state.text(node.fieldID) == "23" && calls.isEmpty)
        if tab {
            editor.insertTab(nil)
        } else {
            try #require(window.makeFirstResponder(nil))
        }
        try await Task.sleep(for: .milliseconds(70))
        #expect(calls.isEmpty && input.currentEditor() == nil)
        #expect(draft.state.text(node.fieldID) == "23" && input.stringValue == "23")
        // SwiftUI owns the accessible field. Its private NSTextField editor
        // receives input but is not the element presented to assistive tools.
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        _ = host.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 20, y: 20)))
        var nodes = [host as AnyObject]
        var seen = Set<ObjectIdentifier>()
        var names = [String]()
        while let element = nodes.popLast(), seen.count < 500 {
            guard seen.insert(ObjectIdentifier(element)).inserted else { continue }
            if let accessible = element as? NSAccessibilityProtocol,
               accessible.accessibilityValue() as? String == "23" {
                names += [element.accessibilityLabel?(), element.accessibilityTitle?()].compactMap { $0 }
            }
            nodes += (element.accessibilityChildren?() ?? []).map { $0 as AnyObject }
        }
        #expect(names.contains { $0 == title || $0 == title + " *" },
                "Missing native name: \(title), saw \(names)")
        try #require(window.makeFirstResponder(input))
        let next = try #require(input.currentEditor() as? NSTextView)
        next.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await Task.sleep(for: .milliseconds(60))
        #expect(calls == [node.text("action")])
    }
}
#endif
