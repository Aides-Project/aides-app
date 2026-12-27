#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentNoteSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_NOTES_FIXTURE"] != nil))
    func realPageInNativeWindowAndReadOnlyExcerpt() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_NOTES_FIXTURE"]))
        func read(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
        }
        let page = try read("views/apple-notes.json")
        let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json"),
                          "fr": JSON.object(["ui.notes.search": .string("Rechercher")])]
        for language in ["en", "zh-Hans", "fr"] {
            let workspace = Workspace(preview: true)
            workspace.deviceID = UUID()
            workspace.isConnected = true
            let fixture = try Fixture()
            fixture.definition = try UnpackedComponentFixture(at: root).connector("apple-notes")
            fixture.page = try ComponentPage(page, tables: tables, preferences: [language])
            fixture.client.componentPreferences = [language]
            let session = try await fixture.open()
            #expect(Action.allCases.allSatisfy { session.permits($0) })
            #expect(session.label("search") == ["en": "Search", "zh-Hans": "搜索", "fr": "Rechercher"][language])
            #expect(session.label("edit") == (language == "zh-Hans" ? "编辑纯文本" : "Edit plain text"))
            try await mount(fixture, workspace: workspace)
            #expect(fixture.requests.isEmpty && fixture.pages == 1)
            workspace.isConnected = true
            try await fixture.list(session)
            try await snapshot(session, workspace, fixture, language, "list")
            try await fixture.get(session, text: "Travel II\nOnly this phrase\n<a href='test'>literal</a>", writable: false)
            try await snapshot(session, workspace, fixture, language, "readonly")
            #expect(fixture.requests.count == 2)
            try await fixture.get(session)
            session.edit(.append)
            session.type("Check the departure time.")
            try await snapshot(session, workspace, fixture, language, "append")
            session.save()
            try await fixture.idle(session)
            let prompt = try #require(session.waiting)
            fixture.response = .object(["status": .string("failed"), "appleFailure": .string("conflict")])
            session.decide(prompt, allow: true)
            try await fixture.idle(session)
            try await fixture.get(session, text: "Travel II\nThe train leaves at 5.")
            try await snapshot(session, workspace, fixture, language, "compare")
            session.close()
            let changed = page.items("actions").map { action in
                action.fieldID == "append" ? action.updating("input", action["input"]?.updating("revision", .string("fixed"))) : action
            }
            fixture.page = try ComponentPage(page.updating("actions", .array(changed)), tables: tables)
            let retained = try await fixture.open()
            #expect(!retained.permits(.append) && retained.permits(.get))
        }
    }

    private func mount(_ fixture: Fixture, workspace: Workspace) async throws {
        workspace.state.devices = [fixture.target]
        let panel = ComponentNotesPanel(workspace: workspace, client: fixture.client,
                                        binding: fixture.binding, alias: fixture.page.title)
        let view = NSHostingView(rootView: ScrollView { panel }.frame(width: 360, height: 420))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        func loaded(_ node: NSView) -> Bool { node is NSTextField || node.subviews.contains(where: loaded) }
        for _ in 0..<60 where !loaded(view) {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(loaded(view))
        switch fixture.client.componentPreferences?.first {
        case "zh-Hans":
            // A new device with the old display name must not inherit the editor.
            workspace.state.devices = [PairedDevice(name: fixture.target.name)]
        case "fr":
            fixture.enabled = []
            await fixture.client.refresh(force: true)
        default:
            workspace.isConnected = false
        }
        for _ in 0..<60 where loaded(view) {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(!loaded(view))
        workspace.state.devices = [fixture.target]
        if fixture.enabled.isEmpty {
            fixture.enabled = Action.allCases.map(\.rawValue)
            await fixture.client.refresh(force: true)
        }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        #expect(!loaded(view) && fixture.requests.isEmpty)
    }

    private func snapshot(_ session: ComponentNoteSession, _ workspace: Workspace, _ fixture: Fixture,
                          _ language: String, _ state: String) async throws {
        let context = SelectionContext(workspace: workspace, workspaceID: fixture.workspaceID,
                                       client: fixture.client, ask: nil, active: { true })
        for narrow in [false, true] {
            let width: CGFloat = narrow ? 360 : 675
            let dark = narrow == (language == "zh-Hans")
            let type = DesktopTypography(ui: narrow ? 18 : 14, content: narrow ? 22 : 16)
            let content = VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: session.page.title).desktopUIFont(.title2, weight: .semibold)
                Text(verbatim: "Test Mac · Test · Inbox").desktopUIFont(.callout).foregroundStyle(.secondary)
                ComponentNoteForm(workspace: workspace, session: session)
            }.padding(18).frame(width: width, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.selectionContext, context)
                .environment(\.desktopTypography, type)
                .environment(\.desktopAccent, DesktopAccent(narrow ? .orange : .blue))
                .environment(\.colorScheme, dark ? .dark : .light).font(type.uiFont(.body))
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            #expect(abs(view.bounds.width - width) < 1)
            if state == "readonly" {
                func textView(_ node: NSView) -> SelectionTextView? {
                    if let field = node as? SelectionTextView { return field }
                    for child in node.subviews { if let match = textView(child) { return match } }
                    return nil
                }
                let field = try #require(textView(view))
                #expect(!field.isEditable && field.string == session.note?.text)
                #expect(field.textStorage?.attribute(.link, at: 30, effectiveRange: nil) == nil)
                #expect((field.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == type.contentSize)
                field.setSelectedRange((field.string as NSString).range(of: "this phrase"))
                let menu = try #require(field.actions?.menu(nil, in: field))
                #expect(menu.items.contains { $0.identifier?.rawValue == "aides.selection.note" })
                #expect(SelectionMenu.excerpt(field)?.text == "this phrase")
                #expect(field.actions?.source == session.binding)
            }
            if let path = ProcessInfo.processInfo.environment["AIDES_NOTES_EVIDENCE"] {
                let directory = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: directory.appending(path: "notes-\(state)-\(language)-\(Int(width)).png"))
            }
        }
    }
}
#endif
