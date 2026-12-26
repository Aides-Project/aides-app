import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

@MainActor
struct EcoSearchSubmitTests {
    @Test func onlyVisibleButtonsInThisScopeReplaceTheInlineControl() {
        let button = ComponentJSON.object(["type": .string("button"), "action": .string("find"),
                                           "visibleWhen": .string("ready")])
        func container(_ type: String, _ child: ComponentJSON) -> ComponentJSON {
            .object(["type": .string(type), "children": .array([child])])
        }
        let row = container("row", button).updating("visibleWhen", .string("expanded"))
        func matches(_ nodes: [ComponentJSON], _ flags: Set<String> = ["ready","expanded"]) -> Bool {
            ComponentRenderer.hasSubmitButton("find", in: nodes) {
                $0["visibleWhen"] == nil || flags.contains($0.text("visibleWhen"))
            }
        }
        #expect(matches([button]))
        #expect(matches([container("stack", row)]))
        #expect(!matches([row], ["ready"]))
        #expect(!matches([row], ["expanded"]))
        #expect(!matches([]))
        #expect(!matches([button.updating("action", .string("more"))]))
        #expect(!matches([button.updating("type", .string("input"))]))
        for boundary in ["form","group","sheet","table","list","result"] {
            #expect(!matches([container(boundary, row)]))
        }
    }

    #if DEBUG
    // scripts/eco-uiqa.py prepares these local packages. Send Return only to the
    // field editor inside an isolated window. No system events or service calls.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_RETURN"] != nil))
    func returnSubmitsExactlyOnceAndHonorsButtonGates() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_RETURN"])
        let root = URL(fileURLWithPath: path)
        let cases = ["research/views/crossref", "books/views/googlebooks", "books/views/openlibrary",
                     "movies/views/reference", "nutrition/views/usda", "youtube/views/search", "zotero/views/offline"]
        var fields = 0
        for name in cases {
            let page = try ComponentPreview.Fixture(arguments: [
                "--component-preview", root.appending(path: name + ".json").path, "--component-language", "en"
            ]).page
            for node in page.controls where ["input","search"].contains(node.text("type")) && node["action"] != nil {
                let action = node.text("action")
                try #require(ComponentRenderer.hasSubmitButton(action, in: page.controls, visible: { _ in true }))
                try await checkReturn(page, node, expected: [action])
                fields += 1
                print("Return", name, node.fieldID, action)
                if name == "research/views/crossref" {
                    try await checkReturn(page, node, value: "  ", expected: [])
                    try await checkReturn(page, node, locked: true, expected: [])
                    try await checkReturn(page, node, completed: action, expected: [])
                    let standalone = try ComponentPage(.object([
                        "title": .string("Library"), "layout": .array([
                            .object(["type": .string("input"), "title": .string("Query"),
                                     "id": .string(node.fieldID), "action": .string(action)])
                        ]), "actions": .array(page.content.items("actions"))
                    ]))
                    try await checkReturn(standalone, node, expected: [action])
                }
            }
        }
        #expect(fields == 11)
    }

    private func checkReturn(_ page: ComponentPage, _ node: ComponentJSON, value: String = "12345",
                             locked: Bool = false, completed: String? = nil, expected: [String]) async throws {
        let state = (page.content["state"] ?? .object([:])).updating(node.fieldID, .string(value))
        var calls = [String]()
        let renderer = ComponentRenderer(page: page, data: [:], state: .constant(state),
            perform: { action, row in
                #expect(row == .null)
                calls.append(action)
            }, navigate: { _ in Issue.record("Unexpected navigation") }, preview: true,
            completedAppleWrite: completed, cloudflareOperations: locked ? [] : nil)
        let host = NSHostingView(rootView: renderer.padding().frame(width: 680))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        func field(in view: NSView) -> NSTextField? {
            if let input = view as? NSTextField, input.isEditable, input.stringValue == value { return input }
            for child in view.subviews {
                if let input = field(in: child) { return input }
            }
            return nil
        }
        let input = try #require(field(in: host))
        try #require(window.makeFirstResponder(input))
        let editor = try #require(input.currentEditor() as? NSTextView)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await Task.sleep(for: .milliseconds(45))
        #expect(calls == expected)
        #expect(!window.isVisible)
    }
    #endif
}
