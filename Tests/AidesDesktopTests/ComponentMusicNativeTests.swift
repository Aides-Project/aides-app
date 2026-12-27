#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

extension ComponentMusicSessionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MUSIC_FIXTURE"] != nil))
    func packagedViewInNativeWindowsWithSyntheticMetadata() async throws {
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AIDES_MUSIC_FIXTURE"]))
        func read(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
        }
        let page = try read("views/music.json")
        let tables = try ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json"),
                          "fr": JSON.object(["ui.music.search": .string("Rechercher")])]
        for language in ["en", "zh-Hans", "fr"] {
            let workspace = Workspace(preview: true)
            let paired = PairedDevice(name: "Test Mac")
            workspace.state.devices = [paired]
            workspace.deviceID = UUID()
            workspace.isConnected = true
            let fixture = try Fixture()
            fixture.target = .string(paired.id.uuidString)
            fixture.connector = try UnpackedComponentFixture(at: root).connector("music")
            fixture.page = try ComponentPage(page, tables: tables, preferences: [language])
            fixture.client.componentPreferences = [language]
            let session = try await fixture.open()
            #expect(Action.allCases.allSatisfy { session.permits($0) })
            #expect(session.label("search") == ["en": "Search", "zh-Hans": "搜索", "fr": "Rechercher"][language])
            #expect(session.label("append") == (language == "zh-Hans" ? "添加到歌单" : "Add to playlist"))
            try await mount(fixture, workspace: workspace, disconnect: language != "zh-Hans")
            #expect(fixture.requests.isEmpty && fixture.pageReads == 1)
            workspace.isConnected = true
            workspace.state.devices = [paired]
            try await fixture.selectSong(session)
            try await capture(session, workspace, language, "songs")
            try await fixture.selectPlaylist(session)
            try await capture(session, workspace, language, "append")
            #expect(fixture.requests.count == 6)
            session.append()
            try await fixture.idle(session)
            let pending = try #require(session.waiting)
            #expect(pending["review"]?.text("arguments").contains("Artist B") == true)
            #expect(pending["review"]?.text("arguments").contains("Weekend 周末") == true)
            fixture.response = .object(["status": .string("failed"), "appleFailure": .string("revoked")])
            session.decide(pending, allow: true)
            try await fixture.idle(session)
            #expect(session.result == nil && session.song == nil && session.playlist == nil)
            #expect(session.message == session.label("denied"))
            try await capture(session, workspace, language, "revoked")
            session.close()
            fixture.enabled = ["list", "get", "search"]
            let limited = try await fixture.open()
            try await fixture.selectPlaylist(limited, revision: "", editable: false)
            #expect(!limited.canChoose && !limited.permits(.createplaylist))
            try await capture(limited, workspace, language, "readonly")
            limited.close()
            let changed = page.items("actions").map { action in
                action.fieldID == "append" ? action.updating("input", action["input"]?.updating("songID", .string("fixed"))) : action
            }
            fixture.enabled = Action.allCases.map(\.rawValue)
            fixture.page = try ComponentPage(page.updating("actions", .array(changed)), tables: tables)
            let unsafe = try await fixture.open()
            #expect(!unsafe.permits(.append) && unsafe.permits(.get))
            unsafe.close()
        }
    }

    /// Replay *synthetic* adapter fixtures only. Nothing here opens Music,
    /// consults MusicKit credentials or sends data to a service.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_MUSIC_CAPTURE"] != nil))
    func metadataFromAdapterMatchesNativeSelections() async throws {
        let env = ProcessInfo.processInfo.environment
        let path = try #require(env["AIDES_MUSIC_CAPTURE"])
        let root = URL(fileURLWithPath: try #require(env["AIDES_MUSIC_FIXTURE"]))
        let cases = try JSONDecoder().decode([JSON].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        func read(_ path: String) throws -> JSON {
            try JSONDecoder().decode(JSON.self, from: Data(contentsOf: root.appending(path: path)))
        }
        let f = try Fixture()
        f.connector = try UnpackedComponentFixture(at: root).connector("music")
        f.page = try ComponentPage(read("views/music.json"),
                                   tables: ["en": read("locales/en.json"), "zh-Hans": read("locales/zh-Hans.json")])
        let s = try await f.open()
        var actions: Set<Action> = []
        for entry in cases {
            let action = try #require(Action(rawValue: entry.text("operation")))
            let input = try #require(entry["input"])
            let output = try #require(entry["output"])
            f.reply(output)
            let count = f.requests.count
            switch action {
            case .list, .search:
                s.category(try #require(LibraryMusicKind(rawValue: input.text("kind"))))
                if action == .search { s.changeQuery(input.text("query")) }
                s.browse(action)
            case .get:
                let row = s.saved ?? s.result?.rows.first(where: { $0.id == input.fieldID })
                s.details(try #require(row))
            case .open:
                let row = try #require(s.result?.rows.first(where: { $0.id == input.fieldID }))
                s.choose(row)
                s.locate(row)
            case .createplaylist:
                s.changeName(input.text("name"))
                s.create()
            case .append:
                s.choose(try #require(s.result?.item))
                s.append()
            }
            try await f.idle(s)
            try #require(f.requests.count == count + 1)
            #expect(f.requests.last?["operation"] == entry["operation"] && f.requests.last?["input"] == input)
            s.decide(try #require(s.waiting), allow: true)
            try await f.idle(s)
            if action.mutation {
                #expect(action == .open ? s.opened : s.saved != nil)
            }
            #expect(s.message == nil && !s.uncertain)
            actions.insert(action)
        }
        #expect(actions == Set(Action.allCases))
        #expect(s.result?.item?.kind == .playlist && s.result?.rows.first?.kind == .song)
        s.close()
    }

    private func mount(_ fixture: Fixture, workspace: Workspace, disconnect: Bool) async throws {
        let panel = ComponentMusicPanel(workspace: workspace, client: fixture.client,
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
        if disconnect { workspace.isConnected = false }
        else { workspace.state.devices = [] }
        for _ in 0..<60 where loaded(view) {
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        #expect(!loaded(view))
    }

    private func capture(_ session: Session, _ workspace: Workspace, _ language: String, _ state: String) async throws {
        for narrow in [false, true] {
            let dark = narrow == (language == "zh-Hans")
            let width: CGFloat = narrow ? 360 : 690
            let type = DesktopTypography(ui: narrow ? 18 : 14, content: narrow ? 22 : 16)
            let content = VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: session.page.title).desktopUIFont(.title2, weight: .semibold)
                ComponentMusicForm(workspace: workspace, session: session)
            }.padding(18).frame(width: width, alignment: .leading)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.desktopTypography, type)
                .environment(\.desktopAccent, DesktopAccent(narrow ? .orange : .blue))
                .environment(\.colorScheme, dark ? .dark : .light).font(type.uiFont(.body))
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(125))
            window.setContentSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            #expect(abs(view.bounds.width - width) < 1)
            if let path = ProcessInfo.processInfo.environment["AIDES_MUSIC_EVIDENCE"] {
                let directory = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let data = try #require(image.representation(using: .png, properties: [:]))
                try data.write(to: directory.appending(path: "music-\(state)-\(language)-\(Int(width)).png"))
            }
        }
    }
}
#endif
