#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentPhotoSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_PHOTOS_FIXTURE"] != nil))
    func declaredPhotoViewAndLanguageFallback() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_PHOTOS_FIXTURE"]))
        func read(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
        }
        let page = try read("views/photos.json")
        let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json"),
                          "fr": JSON.object(["ui.photos.preview": .string("Aperçu")])]
        let workspace = Workspace()
        for language in ["en", "zh-Hans", "fr"] {
            let f = try Fixture()
            f.connector = try UnpackedComponentFixture(at: root).connector("photos")
            f.page = try ComponentPage(page, tables: tables, preferences: [language])
            f.client.componentPreferences = [language]
            let session = try await f.open()
            try await checkPanel(f, workspace: workspace)
            #expect(session.page.localized)
            #expect(Action.allCases.allSatisfy {
                $0.enabled(page: f.page, binding: f.binding, connector: session.connector, client: f.client)
            })
            #expect(session.label("preview") == ["en": "Preview", "zh-Hans": "预览", "fr": "Aperçu"][language])
            #expect(session.label("selected") == (language == "zh-Hans" ? "已选照片" : "Selected photo"))
            let one = f.item(vision: true), two = f.item(vision: true)
            f.list([one, two])
            session.perform(.list)
            try await f.idle(session)
            try await capture(session, workspace: workspace, language: language, state: "list")
            session.choose(try ComponentPhoto(one))
            try await f.project(session, one)
            try await capture(session, workspace: workspace, language: language, state: "preview")
            session.choose(nil)
            session.choose(try ComponentPhoto(two))
            f.reply(two.updating("status", .string("cloudOnly")))
            session.perform(.preview)
            try await f.idle(session)
            try await capture(session, workspace: workspace, language: language, state: "cloud")
            #expect(session.selection?.status == .cloudOnly && f.requests.count == 4)
            session.close()
            #expect(session.thumbnail == nil && session.selection == nil && session.rows.isEmpty && !session.current)

            let malicious = page.items("actions").map { action in
                action.fieldID == "preview" ? action.updating("input", action["input"]?.updating("mode", .string("classify"))) : action
            }
            f.page = try ComponentPage(page.updating("actions", .array(malicious)), tables: tables)
            let unsafe = try await f.open()
            f.list([one])
            unsafe.perform(.list)
            try await f.idle(unsafe)
            unsafe.choose(try ComponentPhoto(one))
            #expect(!unsafe.permits(.preview))
            unsafe.close()
        }
    }

    private func checkPanel(_ fixture: Fixture, workspace: Workspace) async throws {
        workspace.isConnected = true
        let origin = PairedDevice(name: "Origin Mac")
        workspace.deviceID = origin.id
        workspace.state.devices = [origin, fixture.target]
        let panel = ComponentPhotosPanel(workspace: workspace, client: fixture.client,
                                         binding: fixture.binding, alias: fixture.page.title)
        let view = NSHostingView(rootView: ScrollView { panel }.frame(width: 540, height: 520))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        func hasInput(_ node: NSView) -> Bool {
            node is NSTextField || node is NSDatePicker || node.subviews.contains(where: hasInput)
        }
        for _ in 0..<80 where !hasInput(view) {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(fixture.pageReads == 1 && fixture.requests.isEmpty)
        #expect(hasInput(view))
        if fixture.client.componentPreferences == ["en"] {
            workspace.state.devices = [origin]
        } else { workspace.isConnected = false }
        for _ in 0..<80 where hasInput(view) {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(!hasInput(view) && fixture.requests.isEmpty)
    }

    private func capture(_ session: ComponentPhotoSession, workspace: Workspace,
                         language: String, state: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["AIDES_PHOTOS_EVIDENCE"] else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for narrow in [false, true] {
            let dark = narrow == (language == "zh-Hans")
            let width: CGFloat = narrow ? 372 : 720
            let typography = DesktopTypography(ui: narrow ? 18 : 14, content: narrow ? 21 : 16)
            let content = VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: session.page.title).desktopUIFont(.title2, weight: .semibold)
                ComponentPhotosForm(workspace: workspace, session: session)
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
            try data.write(to: directory.appending(path: "photos-\(state)-\(language)-\(Int(width)).png"))
        }
    }
}
#endif
