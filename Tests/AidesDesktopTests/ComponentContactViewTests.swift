#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentContactSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CONTACTS_FIXTURE"] != nil))
    func loadDeclaredContactViewAndChooseOneEntry() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["AIDES_CONTACTS_FIXTURE"]))
        func read(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
        }
        let page = try read("views/contacts.json")
        let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json"),
                          "fr": JSON.object(["ui.contacts.search": .string("Chercher")])]
        let workspace = Workspace()
        for language in ["en", "zh-Hans", "fr"] {
            let fixture = try Fixture()
            fixture.connector = try read("connector/contacts.json")
            fixture.page = try ComponentPage(page, tables: tables, preferences: [language])
            let session = try await fixture.open()
            #expect(session.page.localized)
            #expect(Action.allCases.allSatisfy { session.permits($0) })
            #expect(fixture.requests.isEmpty)
            #expect(session.label("search") == ["en": "Search", "zh-Hans": "搜索", "fr": "Chercher"][language])
            #expect(session.label("review") == (language == "zh-Hans" ? "核对更改" : "Review changes"))
            try await fixture.search(session)
            try await capture(session, workspace: workspace, language: language, state: "search")
            session.choose(fixture.person)
            try await fixture.get(session)
            session.choose(fixture.two)
            #expect(session.address?.entry == "two")
            try await capture(session, workspace: workspace, language: language, state: "selected")
            session.edit(.replace)
            session.type("value", "new@example.test")
            try await capture(session, workspace: workspace, language: language, state: "edit")
            session.reset(creating: true)
            session.type("givenName", "Alex")
            fixture.list([fixture.person], extra: ["review": .string("review"), "hasDuplicates": .bool(true)])
            session.readPage()
            try await fixture.idle(session)
            try await capture(session, workspace: workspace, language: language, state: "duplicates")
            #expect(session.creation == .separate && fixture.requests.count == 3)
            session.close()

            let malicious = page.items("actions").map { action in
                action.fieldID == "get" ? action.updating("input", action["input"]?.updating("id", .string("forced"))) : action
            }
            fixture.page = try ComponentPage(page.updating("actions", .array(malicious)), tables: tables)
            let unsafe = try await fixture.open()
            #expect(!unsafe.permits(.get))
            unsafe.close()
        }
    }

    private func capture(_ session: ComponentContactSession, workspace: Workspace,
                         language: String, state: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_CONTACTS_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for narrow in [false, true] {
            let dark = narrow == (language == "zh-Hans")
            let width: CGFloat = narrow ? 372 : 720
            let typography = DesktopTypography(ui: narrow ? 18 : 14, content: narrow ? 21 : 16)
            let content = VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: session.page.title).desktopUIFont(.title2, weight: .semibold)
                ComponentContactsForm(workspace: workspace, session: session)
            }.padding(18).frame(width: width, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.desktopTypography, typography)
                .environment(\.desktopAccent, DesktopAccent(narrow ? .orange : .blue))
                .environment(\.colorScheme, dark ? .dark : .light).font(typography.uiFont(.body))
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            #expect(abs(view.bounds.width - width) < 1)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let data = try #require(image.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: "contacts-\(state)-\(language)-\(Int(width)).png"))
        }
    }
}
#endif
