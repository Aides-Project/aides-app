#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension IWorkTemplateTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_IWORK_FIXTURES"] != nil))
    func renderAndPressOnlyApprovedTemplateRows() async throws {
        let env = ProcessInfo.processInfo.environment
        let fixtures = URL(fileURLWithPath: try #require(env["AIDES_IWORK_FIXTURES"]))
        for (package, view, connector) in [("documents","pages","applepages"),
                                           ("spreadsheets","numbers","numbers"),
                                           ("presentations","keynote","applekeynote")] {
            let root = fixtures.appending(path: "pkg-\(package)/component")
            func read(_ path: String) throws -> JSON {
                try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
            }
            let json = try read("views/\(view).json")
            let services = try UnpackedComponentFixture(at: root).connector(connector)
            let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json"),
                              "fr": JSON.object(["ui.template_clear": .string("Effacer")])]
            for language in ["en", "zh-Hans", "fr"] {
                let page = try ComponentPage(json, tables: tables, preferences: [language])
                let fixture = try Fixture("apple." + view, page: page, operations: services)
                let source = try await fixture.source()
                try #require(source.browse && source.create)
                let draft = TemplateScreen.Draft()
                draft.form = try fixture.submitted()
                draft.form.fields = draft.form.fields.updating("newName", .string("Demo." + (view == "keynote" ? "key" : view)))
                _ = try draft.form.begin(#require(page.action("templates")), row: .null, data: [:])
                let items = result.updating("next", nil)
                try draft.choice.accept(items, approval: .string(UUID().uuidString), source: source, form: draft.form)
                draft.form.result = items
                let sheet = try #require(page.controls.first { $0.text("type") == "sheet" })
                let content = try ComponentPage(json.updating("layout", .array(sheet.items("children"))),
                                                tables: tables, preferences: [language])
                let dark = language == "zh-Hans"
                let width: CGFloat = dark ? 364 : 588
                let type = DesktopTypography(ui: dark ? 18 : 14)
                func screen(_ config: ComponentPage) -> some View {
                    TemplateScreen(page: config, source: source, draft: draft, fixture: fixture)
                        .environment(\.desktopTypography, type).font(type.uiFont(.body))
                        .environment(\.colorScheme, dark ? .dark : .light)
                }
                let body = screen(content)
                    .padding(18).frame(width: width, alignment: .leading)
                    .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: body)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: .titled, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                defer { window.close() }
                window.contentView = host
                func settle(_ phase: String) async throws {
                    try await Task.sleep(for: .milliseconds(120))
                    window.setContentSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    #expect(abs(host.bounds.width - width) < 1)
                    if let path = env["AIDES_IWORK_EVIDENCE"] {
                        let dir = URL(fileURLWithPath: path)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: rep)
                        let data = try #require(rep.representation(using: .png, properties: [:]))
                        try data.write(to: dir.appending(path: "\(view)-\(language)-\(phase).png"))
                    }
                }
                // Also mount the actual result/field individually. The last button
                // is the second item or Clear, independent of translated line heights.
                // Deliver events only to this private window, never to NSApp.
                func press(_ node: JSON) async throws {
                    let subset = try ComponentPage(json.updating("layout", .array([node])),
                                                   tables: tables, preferences: [language])
                    let view = NSHostingView(rootView: screen(subset).frame(width: width, alignment: .leading))
                    let target = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                          styleMask: .titled, backing: .buffered, defer: false)
                    target.isReleasedWhenClosed = false
                    defer { target.close() }
                    target.contentView = view
                    target.alphaValue = 0
                    target.orderBack(nil)
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(140))
                    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        let click = try #require(NSEvent.mouseEvent(with: kind, location: NSPoint(x: 33, y: 14),
                            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                        target.sendEvent(click)
                    }
                    try await Task.sleep(for: .milliseconds(80))
                }
                try await settle("list")
                #expect(draft.actions.isEmpty && draft.choice.selected == nil)
                try await press(#require(page.resultNode(for: "templates")))
                try await settle("selected")
                try #require(draft.form.fields.text(source.field) == "token-B")
                #expect(draft.form.result == nil && draft.choice.list == nil)
                let label = ["en": "Clear selection", "zh-Hans": "清除选择", "fr": "Effacer"][language]
                #expect(page.copy.message("ui.template_clear") == label)
                let field = sheet.items("children").first { $0.fieldID == source.field }
                try await press(#require(field))
                try await settle("cleared")
                #expect(draft.form.fields.text(source.field).isEmpty && draft.choice.selected == nil)
                #expect(draft.actions.isEmpty && fixture.requests.isEmpty && !window.isVisible)
            }
        }
    }
}

private struct TemplateScreen: View {
    @MainActor @Observable final class Draft {
        var form = ComponentActionForm()
        var choice = IWorkTemplateChoice()
        var actions = [String]()
    }

    let page: ComponentPage
    let source: IWorkTemplateSource
    let draft: Draft
    let fixture: IWorkTemplateTests.Fixture

    var body: some View {
        ComponentRenderer(page: page, data: [:],
            state: Binding(get: { draft.form.fields }, set: { draft.form.fields = $0 }),
            result: draft.form.result, resultAction: draft.form.actionID,
            perform: { id, _ in draft.actions.append(id) }, navigate: { draft.actions.append($0) },
            binding: fixture.binding,
            connector: fixture.client.bindings.first { $0.fieldID == "grant" },
            appleDevice: { _ in "Test Mac" },
            templates: IWorkTemplateControls(source: source, choice: draft.choice) { row in
                _ = draft.choice.select(row, source: source, form: &draft.form)
            })
    }
}
#endif
