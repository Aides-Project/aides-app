#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension EcoUIQATests {
    /// Check a real read button's action ID, resolved input and single dispatch.
    /// Each Skill's Add button must report the correct unbound setup target.
    /// Deliberately stop at the editor callback, without creating a binding.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_BUTTONS"] != nil))
    func nativeButtons() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_ECO_UIQA_BUTTONS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
            root.appending(path: "research/views/crossref.json").path, "--component-language", "en"])
        let state = ComponentJSON.object(["doi": .string("10.1234/example")])
        var actions: [String] = []
        let form = ComponentRenderer(page: fixture.page, data: [:], state: .constant(state), perform: { action, row in
            actions.append(action)
            #expect(row == .null)
        }, navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
        try await press(form, "component-action-verifydoi")
        try #require(actions == ["verifydoi"])
        let action = try #require(fixture.page.action("verifydoi"))
        let input = try ComponentPage.parameters(action, state: state, row: .null, data: [:], result: nil)
        #expect(input == state)

        try await skillButtons(root: root)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_BUTTONS"] != nil))
    func groupButtons() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_GROUP_UIQA_BUTTONS"]))
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) != .success {
            NSApplication.shared.finishLaunching()
        }
        for language in ["en", "zh-Hans"] {
            let fixture = try ComponentPreview.Fixture(arguments: ["--component-preview",
                root.appending(path: "encyclopedia/views/wikipedia.json").path, "--component-language", language])
            let state = try #require(fixture.page.content["state"])
                .updating("language", .string("fr")).updating("query", .string("Paris"))
            var actions = [String]()
            let form = ComponentRenderer(page: fixture.page, data: [:], state: .constant(state), perform: { id, row in
                #expect(row == .null)
                actions.append(id)
            }, navigate: { _ in Issue.record("Unexpected navigation") }, preview: true)
            try await press(form, "component-action-search")
            try #require(actions == ["search"])
            let action = try #require(fixture.page.action("search"))
            let input = try ComponentPage.parameters(action, state: state, row: .null, data: [:], result: nil)
            #expect(input == .object(["language": .string("fr"), "query": .string("Paris")]))
            print("UIQA encyclopedia search", language)
        }
        try await skillButtons(root: root)
    }

    private func skillButtons(root: URL) async throws {
        func read(_ name: String) throws -> ComponentJSON {
            try ComponentJSONDocument.decode(Data(contentsOf: root.appending(path: name)), path: name)
        }
        let workspace = Workspace(preview: true)
        let client = ComponentClient(area: UUID()) { _ in
            Issue.record("Unexpected skill transport")
            throw ServerError.invalidResponse
        }
        let packages = try read("index.json").items("packages")
        var count = 0
        for package in packages {
            let id = package.fieldID
            let manifest = try read(id + "/component.json")
            let item = ComponentJSON.object(["id": .string(id), "manifest": manifest, "locales": .object([
                "en": try read(id + "/locales/en.json"), "zh-Hans": try read(id + "/locales/zh-Hans.json")
            ])])
            for skill in manifest.items("skills") {
                var calls = 0
                let entry = ComponentEntrySettings(workspace: workspace, client: client, revision: 1, item: item,
                    entry: skill, kind: "skill", confirmation: .constant(nil), error: .constant(nil),
                    edit: { existing in
                        #expect(existing == nil)
                        calls += 1
                    })
                try await press(entry, "add-binding-" + id + "-skill-" + skill.fieldID)
                #expect(calls == 1)
                count += 1
            }
        }
        try #require(count > 0)
        print("UIQA AX read and skill setup buttons", count)
    }

    private func press(_ body: some View, _ identifier: String) async throws {
        let host = NSHostingView(rootView: body.padding().frame(width: 580))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        var identifiers = Set<String>()
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(70))
            host.layoutSubtreeIfNeeded()
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
            _ = host.accessibilityHitTest(window.convertPoint(toScreen: NSPoint(x: 24, y: 24)))
            var nodes = [host as AnyObject]
            var seen = Set<ObjectIdentifier>()
            while let node = nodes.popLast(), seen.count < 500 {
                guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
                if let id = node.accessibilityIdentifier?() { identifiers.insert(id) }
                if node.accessibilityIdentifier?() == identifier && node.isAccessibilityEnabled?() != false,
                   node.accessibilityPerformPress?() == true {
                    try await Task.sleep(for: .milliseconds(40))
                    return
                }
                nodes += (node.accessibilityChildren?() ?? []).map { $0 as AnyObject }
            }
        }
        Issue.record("AX action not available: \(identifier), saw \(identifiers.sorted())")
    }
}
#endif
